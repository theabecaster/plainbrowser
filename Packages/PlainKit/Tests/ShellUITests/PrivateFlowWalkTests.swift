#if os(iOS)
import BrowserCore
import DesignSystem
import Foundation
@testable import ShellUI
import Storage
@testable import TabGalleryUI
import Testing
import UIKit
@testable import WebEngine

/// The chrome is drawn from the state, whatever way led to it (docs/research/tabs-private-flow.md):
/// after every step into, through and out of private, and to one tab or none, what shows is what a
/// full refresh of the same state shows. A difference is a control that waits for a return to the
/// front (owner, 2026-12-22: the private start screen without its buttons).
@MainActor @Suite(.serialized, .timeLimit(.minutes(5)))
struct PrivateFlowWalkTests {
    enum Width: CaseIterable { case phone, wide }

    /// One step a person can take.
    enum Step: CaseIterable {
        case newTab, newPrivateTab, newOfKind, load, leavePrivate, closeShown, closeOther
        case openSwitcher, otherSide, switcherNewTab, switcherCloseCard, switcherCloseAll, leaveSwitcher
        case openField, closeField, resign, activate
    }

    /// What the chrome shows, as a person would tell two screens apart.
    struct Chrome: Equatable, CustomStringConvertible {
        var parts: [String: String] = [:]
        var description: String { parts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ") }
        func differences(from other: Chrome) -> [String] {
            Set(parts.keys).union(other.parts.keys).sorted().compactMap { key in
                parts[key] == other.parts[key] ? nil : "\(key): \(parts[key] ?? "-") should be \(other.parts[key] ?? "-")"
            }
        }
    }

    @Test(arguments: Width.allCases, [TabLayout.above, .left])
    func everyStepLeavesTheChromeAsARefreshDraws(width: Width, layout: TabLayout) async throws {
        guard width == .wide || layout == .above else { return }
        var found: [String: String] = [:]
        for seed in 1...4 {
            let (browser, window) = try await Self.makeHost(width: width, layout: layout)
            defer { Self.tearDown(browser, in: window) }
            var random = SplitMix(seed: UInt64(seed))
            var path: [String] = []
            for _ in 0..<40 {
                let step = Step.allCases[Int(random.next() % UInt64(Step.allCases.count))]
                guard Self.take(step, in: browser) else { continue }
                path.append("\(step)")
                let shown = await Self.chromeAtRest(browser)
                Self.refresh(browser)
                let refreshed = await Self.chromeAtRest(browser)
                for difference in shown.differences(from: refreshed) where found[difference] == nil {
                    found[difference] = path.suffix(5).joined(separator: " > ")
                }
            }
        }
        for (difference, path) in found.sorted(by: { $0.key < $1.key }) {
            Issue.record("\(width) \(layout): \(difference), after \(path)")
        }
    }

    /// A keyboard's show with no hide after it, and no keyboard: the start screen keeps Search and
    /// its shortcuts, in both modes, and they take touches (owner, 2026-12-22).
    @Test(arguments: Width.allCases, [false, true])
    func aKeyboardShowWithNoHideLeavesTheStartButtons(width: Width, isPrivate: Bool) async throws {
        let (browser, window) = try await Self.makeHost(width: width, layout: .above)
        defer { Self.tearDown(browser, in: window) }
        browser.openNewTab(private: isPrivate)
        browser.dismissSearchSheet(.escape)
        await Self.settle(browser)
        let start = browser.tabsUI.start
        try #require(start.showsButtons && start.isPrivate == isPrivate)
        NotificationCenter.default.post(name: UIResponder.keyboardWillShowNotification, object: nil)
        await Self.settle(browser)
        #expect(start.showsButtons)
        start.setNeedsLayout()
        start.layoutIfNeeded()
        #expect(start.showsButtons && start.takesTouches)
    }

    /// New Tab with no tabs: the tab is in the row at once, and the row is there; the next adds one.
    @Test(arguments: [false, true])
    func newTabWithNoTabsShowsTheTabInTheRow(isPrivate: Bool) async throws {
        let (browser, window) = try await Self.makeHost(width: .wide, layout: .above)
        defer { Self.tearDown(browser, in: window) }
        browser.openNewTab(private: isPrivate)
        browser.dismissSearchSheet(.escape)
        await Self.settle(browser)
        browser.closeTab(try #require(browser.currentTab), offer: .toast)
        await Self.settle(browser)
        #expect(browser.duo.layout?.showsStrip == false, "no tabs: no empty row")
        #expect(browser.buttonBar.button(.newTab).alpha == 1)
        browser.newTabButtonTapped()
        // In the tap's own turn: the row and the tab come in with the field.
        #expect(browser.duo.layout?.showsStrip == true)
        #expect(browser.duo.strip?.items.count == 1)
        // The first press's reload has run before the second press asks for its own.
        await Self.rest(browser)
        browser.newTabButtonTapped()
        await Self.rest(browser)
        let strip = try #require(browser.duo.strip)
        #expect(strip.items.count == 2)
        // Both on screen, sharing the row.
        strip.collectionView.layoutIfNeeded()
        let widths = strip.collectionView.visibleCells.map(\.frame.width)
        #expect(browser.view.subviews.filter { $0 is StripWell }.count == 1, "one row")
        #expect(widths.count == 2 && widths.allSatisfy { $0 < strip.view.bounds.width / 2 }, "\(widths)")
    }

    /// The phone bar's New Tab is More's first place, and first in the menu More's hold opens: both
    /// are there with no tabs.
    @Test(arguments: [false, true])
    func thePhoneBarHasNewTabWithNoTabs(isPrivate: Bool) async throws {
        let (browser, window) = try await Self.makeHost(width: .phone, layout: .above)
        defer { Self.tearDown(browser, in: window) }
        browser.openNewTab(private: isPrivate)
        await Self.rest(browser)
        browser.closeTab(try #require(browser.currentTab), offer: .toast)
        await Self.rest(browser)
        #expect(Self.open(browser, isPrivate).isEmpty && browser.showsPrivateMode == isPrivate)
        #expect(browser.newTabItemForMore(browser.currentRules()).count == 1)
        let more = browser.buttonBar.button(.more)
        #expect(more.alpha == 1 && more.isEnabled && more.menu != nil)
    }

    /// With the tabs at the side the bar has no New Tab: the sidebar's own is there with no tabs, in
    /// both modes, and adds one with each press. Hidden, the sidebar is one tap away, as with tabs.
    @Test(arguments: [false, true])
    func theSidebarHasNewTabWithNoTabs(isPrivate: Bool) async throws {
        let (browser, window) = try await Self.makeHost(width: .wide, layout: .left)
        defer { Self.tearDown(browser, in: window) }
        browser.openNewTab(private: isPrivate)
        await Self.rest(browser)
        browser.closeTab(try #require(browser.currentTab), offer: .toast)
        await Self.rest(browser)
        #expect(Self.open(browser, isPrivate).isEmpty && browser.showsPrivateMode == isPrivate)
        let layout = try #require(browser.duo.layout)
        #expect(layout.showsSidebar && layout.sidebar != .hidden)
        let sidebar = try #require(browser.duo.sidebar)
        let button = try #require(Self.find("sideTabs.newTab", in: sidebar.view) as? UIControl)
        #expect(!button.isHidden && button.isEnabled && button.bounds.height >= 44)
        #expect(button.accessibilityLabel == (isPrivate ? "New Private Tab" : "New Tab"))
        for count in 1...2 {
            button.sendActions(for: .primaryActionTriggered)
            await Self.rest(browser)
            #expect(Self.open(browser, isPrivate).count == count)
        }
        // The request alone: `setSidebar` also keeps it in the test app's scene, for the next window.
        browser.duo.sidebarRequest = .hidden
        browser.updateDuoLayout()
        await Self.rest(browser)
        #expect(browser.duo.layout?.sidebar == .hidden)
        #expect(browser.buttonBar.button(.tabs).alpha == 1 && browser.buttonBar.button(.tabs).isEnabled)
    }

    private static func find(_ identifier: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == identifier { return view }
        return view.subviews.lazy.compactMap { find(identifier, in: $0) }.first
    }

    /// Every new tab reaches the row on its own, each press at rest before the next, in one reload;
    /// the row follows the tabs as they close, and as private is left and entered again.
    @Test(arguments: [false, true])
    func eachNewTabShowsInTheRow(isPrivate: Bool) async throws {
        let (browser, window) = try await Self.makeHost(width: .wide, layout: .above)
        defer { Self.tearDown(browser, in: window) }
        browser.openNewTab(private: isPrivate)
        await Self.rest(browser)
        let before = Self.open(browser, isPrivate).count
        #expect(Self.row(browser) == Self.open(browser, isPrivate))
        let strip = try #require(browser.duo.strip)
        for count in 1...3 {
            let applied = strip.reloadApplies
            browser.newTabButtonTapped()
            await Self.rest(browser)
            #expect(Self.open(browser, isPrivate).count == before + count)
            #expect(Self.row(browser) == Self.open(browser, isPrivate), "new tab \(count)")
            #expect(strip.reloadApplies == applied + 1, "new tab \(count): one reload")
        }
        let applied = strip.reloadApplies
        browser.closeTab(try #require(browser.currentTab), offer: .toast)
        await Self.rest(browser)
        #expect(Self.open(browser, isPrivate).count == before + 2)
        #expect(strip.reloadApplies == applied + 1, "one closed: one reload")
        #expect(Self.row(browser) == Self.open(browser, isPrivate), "one closed")

        browser.openNewTab(private: !isPrivate)
        await Self.rest(browser)
        #expect(Self.row(browser) == Self.open(browser, !isPrivate), "the other mode's row")
        browser.openNewTab(private: isPrivate)
        await Self.rest(browser)
        #expect(Self.open(browser, isPrivate).count == before + 3)
        #expect(Self.row(browser) == Self.open(browser, isPrivate), "back again")
    }

    /// A tab opened before the saved session is in is the person's: it is in the row, New Tab and
    /// Tabs are there, and the next New Tab adds one beside it.
    @Test(arguments: [false, true])
    func aTabOpenedDuringLaunchStaysTheirs(isPrivate: Bool) async throws {
        let (browser, window) = try await Self.makeHost(width: .wide, layout: .above, restores: false)
        defer { Self.tearDown(browser, in: window) }
        browser.openNewTab(private: isPrivate)
        let tab = try #require(browser.currentTab)
        await browser.startSession().value
        try #require(browser.tabsUI.isLaunchDone)
        await Self.rest(browser)
        #expect(browser.currentTab === tab && !browser.session.tabs.isFallback(tab.id))
        #expect(Self.open(browser, isPrivate) == [tab.id])
        #expect(Self.row(browser) == [tab.id])
        #expect(browser.buttonBar.button(.newTab).alpha == 1 && browser.buttonBar.button(.tabs).alpha == 1)
        browser.newTabButtonTapped()
        await Self.rest(browser)
        #expect(Self.open(browser, isPrivate).count == 2)
        #expect(Self.row(browser) == Self.open(browser, isPrivate))
    }

    /// A window a page opened is in the row before its page has an address or a title.
    @Test(arguments: [false, true])
    func aPopupShowsInTheRow(isPrivate: Bool) async throws {
        let (browser, window) = try await Self.makeHost(width: .wide, layout: .above)
        defer { Self.tearDown(browser, in: window) }
        browser.openNewTab(private: isPrivate)
        await Self.rest(browser)
        let opener = try #require(browser.currentTab)
        let child = browser.session.pool.makeTab(isPrivate: isPrivate)
        browser.pool(browser.session.pool, didOpen: child, from: opener, ticket: nil)
        await Self.rest(browser)
        #expect(Self.open(browser, isPrivate).contains(child.id))
        #expect(Self.row(browser) == Self.open(browser, isPrivate))
    }

    /// A page that joins the list ("Open as Tab") is in the row, with nothing new to load.
    @Test func aPageThatJoinsTheListShowsInTheRow() async throws {
        let (browser, window) = try await Self.makeHost(width: .wide, layout: .above)
        defer { Self.tearDown(browser, in: window) }
        browser.openNewTab(private: false)
        await Self.rest(browser)
        let page = browser.session.tabs.makeDetachedTab()
        browser.session.tabs.adoptDetached(page)
        browser.show(page)
        await Self.rest(browser)
        #expect(Self.open(browser, false).contains(page.id))
        #expect(Self.row(browser) == Self.open(browser, false))
    }

    /// The field closed, the chrome still, and every reload asked for done.
    private static func rest(_ browser: BrowserViewController) async {
        browser.dismissSearchSheet(.escape)
        _ = await chromeAtRest(browser)
        await settle(browser)
    }

    private static func row(_ browser: BrowserViewController) -> Set<UUID> {
        guard browser.duo.layout?.showsStrip == true, let strip = browser.duo.strip else { return [] }
        return Set(strip.items.keys)
    }

    private static func open(_ browser: BrowserViewController, _ isPrivate: Bool) -> Set<UUID> {
        Set(browser.session.tabs.galleryItems(private: isPrivate).map(\.id))
    }

    /// With nothing open, Tabs in the wide top bar opens the switcher on its empty list, in the mode
    /// on screen, and leaving it comes back to the start screen (2026-12-22).
    @Test(arguments: [false, true])
    func tabsWithNothingOpenOpensTheEmptySwitcher(isPrivate: Bool) async throws {
        let (browser, window) = try await Self.makeHost(width: .wide, layout: .above)
        defer { Self.tearDown(browser, in: window) }
        browser.openNewTab(private: isPrivate)
        browser.dismissSearchSheet(.escape)
        await Self.settle(browser)
        browser.closeTab(try #require(browser.currentTab), offer: .toast)
        await Self.settle(browser)
        #expect(browser.buttonBar.button(.tabs).alpha == 1)
        browser.presentGallery(source: "test")
        #expect(browser.isShowingGallery)
        #expect(browser.tabsUI.galleryTabs?.isShowingPrivateTabs == isPrivate)
        browser.leaveGalleryWithoutChoice()
        // The interval of a bounded poll for the end of the fade.
        for _ in 0..<100 where browser.isShowingGallery { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!browser.isShowingGallery && browser.showsPrivateMode == isPrivate)
        #expect(browser.tabsUI.start.showsButtons)
    }

    // MARK: Steps

    /// Takes `step` when the state offers it; false when it does not apply.
    private static func take(_ step: Step, in browser: BrowserViewController) -> Bool {
        let gallery = browser.isShowingGallery ? browser.tabsUI.galleryTabs : nil
        switch step {
        case .newTab where gallery == nil: browser.openNewTab(private: false)
        case .newPrivateTab where gallery == nil: browser.openNewTab(private: true)
        case .newOfKind where gallery == nil: browser.newTabButtonTapped()
        case .load where gallery == nil: browser.load(URL(string: "https://example.invalid/page")!)
        case .leavePrivate where gallery == nil && browser.showsPrivateMode: browser.leavePrivate()
        case .closeShown where gallery == nil:
            guard let tab = browser.currentTab, browser.currentRules().menuCloseTab else { return false }
            browser.closeTab(tab, offer: .toast)
        case .closeOther where gallery == nil:
            guard let tab = browser.currentTab,
                  let other = browser.session.tabs.entries(private: tab.isPrivate).first(where: { $0.id != tab.id }) else { return false }
            browser.closeTab(browser.session.tabs.tab(other.id), offer: .toast)
        case .openSwitcher where gallery == nil:
            browser.presentGallery(source: "test")
            return browser.isShowingGallery
        case .otherSide:
            guard let gallery else { return false }
            gallery.setShowingPrivateTabs(!gallery.isShowingPrivateTabs)
            browser.tabsUI.gallery?.showList(tick: false)
        case .switcherNewTab:
            guard let gallery else { return false }
            _ = browser.galleryNewTab(private: gallery.isShowingPrivateTabs, profile: gallery.shownProfile)
        case .switcherCloseCard:
            guard let gallery, let item = browser.session.tabs.galleryItems(
                private: gallery.isShowingPrivateTabs, profile: gallery.shownProfile
            ).first else { return false }
            browser.galleryCloseTab(item.id)
        case .switcherCloseAll:
            guard let gallery else { return false }
            browser.galleryCloseAll(private: gallery.isShowingPrivateTabs, profile: gallery.shownProfile)
        case .leaveSwitcher:
            guard gallery != nil else { return false }
            browser.leaveGalleryWithoutChoice()
        case .openField where gallery == nil && !browser.isEditingAddress: browser.beginAddressEditing()
        case .closeField where browser.isEditingAddress: browser.dismissSearchSheet(.escape)
        case .resign where !browser.privateLockUI.isInactive: browser.privateSceneWillResignActive()
        case .activate where browser.privateLockUI.isInactive: browser.privateSceneDidBecomeActive()
        default: return false
        }
        return true
    }

    /// Everything Plain draws from the state, drawn again.
    private static func refresh(_ browser: BrowserViewController) {
        browser.tabsDidChange()
        browser.updateDuoLayout()
        browser.updatePageState()
        browser.updatePrivateShield(animated: false)
    }

    private static func chrome(_ browser: BrowserViewController) -> Chrome {
        var chrome = Chrome()
        for kind in PageButton.allCases {
            let button = browser.buttonBar.button(kind)
            chrome.parts["bar.\(kind)"] = button.alpha == 0 ? "hidden" : button.isEnabled ? "shown" : "dim"
        }
        chrome.parts["private"] = "\(browser.pill.isPrivateTint)"
        chrome.parts["stripTabs"] = browser.duo.strip.map { "\($0.items.count)" } ?? "none"
        chrome.parts["sidebarRows"] = browser.duo.sidebar.map { "\($0.items.count)" } ?? "none"
        chrome.parts["row"] = "\(browser.duo.layout?.showsStrip == true)"
        chrome.parts["listCount"] = "\(browser.duo.pageTabCount)"
        chrome.parts["shield"] = browser.privateLockUI.shield.map { "\($0.look)" } ?? "none"
        let start = browser.tabsUI.start
        chrome.parts["start"] = start.isHidden ? "hidden" : "shown"
        if !start.isHidden {
            chrome.parts["start.private"] = "\(start.isPrivate)"
            chrome.parts["start.receded"] = "\(start.isReceded)"
            chrome.parts["start.buttons"] = start.showsButtons ? "shown" : "aside"
            chrome.parts["start.shortcuts"] = start.shortcutIDs.joined(separator: ",")
        }
        return chrome
    }

    /// The chrome once it has stood still for 150 ms with no switcher on its way out: a change that
    /// is only on its way is not a stuck one.
    private static func chromeAtRest(_ browser: BrowserViewController) async -> Chrome {
        var last = Chrome()
        var still = 0
        for _ in 0..<100 where still < 3 {
            await settle(browser)
            let now = chrome(browser)
            still = now == last && browser.tabsUI.gallery?.view.alpha != 0 ? still + 1 : 0
            last = now
            // The interval of a bounded poll: nothing reports that all of the chrome has landed.
            try? await Task.sleep(for: .milliseconds(50))
        }
        return last
    }

    private static func settle(_ browser: BrowserViewController) async {
        for _ in 0..<3 {
            await Task.yield()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        browser.view.layoutIfNeeded()
    }

    private struct SplitMix {
        var state: UInt64
        init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    // MARK: Host

    static func makeHost(
        width: Width, layout: TabLayout, restores: Bool = true
    ) async throws -> (browser: BrowserViewController, window: UIWindow) {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let browser = BrowserViewController(
            session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
        )
        // Offered, as in the app from its launch on; other suites give and take the process's offer
        // while these tests run.
        browser.messagesUI.offerForTest = true
        // Nothing comes back from the test app's scene: what a window of another test kept there.
        browser.sidePaneUI.didRestore = true
        browser.duo.didRestoreSidebar = true
        let size = width == .wide ? CGSize(width: 669, height: 951) : CGSize(width: 402, height: 874)
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        let horizontal: UIUserInterfaceSizeClass = width == .wide ? .regular : .compact
        window.traitOverrides.horizontalSizeClass = horizontal
        window.traitOverrides.verticalSizeClass = .regular
        browser.traitOverrides.horizontalSizeClass = horizontal
        browser.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = browser
        window.makeKeyAndVisible()
        window.updateTraitsIfNeeded()
        browser.updateTraitsIfNeeded()
        if restores {
            _ = await session.tabs.restoreSession()
            browser.tabsUI.isLaunchDone = true
        }
        browser.duo.tabLayout = layout
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        return (browser, window)
    }

    static func tearDown(_ browser: BrowserViewController, in window: UIWindow) {
        browser.sheetUI.driver.stop()
        browser.tabsUI.closeCovers.removeAll()
        browser.tabsUI.toast.hide(animated: false)
        browser.pill.textField.resignFirstResponder()
        window.isHidden = true
        window.rootViewController = nil
    }
}
#endif
