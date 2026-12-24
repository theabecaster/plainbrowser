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

/// Under the private shield, up or fading (`isUnderPrivateShield`), the tab row, the sidebar and
/// the switcher's cards change at once. Most tests put the shield up by hand, so
/// none needs a device with a passcode. The screen itself is in `PrivateLockTests.testCaptureLeaveMotion`.
@MainActor @Suite(.serialized, .ownMotion, .timeLimit(.minutes(2)))
struct PrivateShieldListTests {
    enum WayOut: CaseIterable {
        /// Leave Private on the locked screen: over a private page, over the switcher on a private
        /// page, and over the switcher's private list on a regular page.
        case button, buttonOverSwitcher, buttonOverPrivateList
        /// Every other way (New Tab from outside, a comment notification) ends in a regular tab
        /// coming on screen.
        case regularTab
    }

    @Test(arguments: WayOut.allCases, [TabLayout.above, .left])
    func leavingChangesTheListsAtOnce(way: WayOut, layout: TabLayout) async throws {
        let (browser, window) = try await Self.makeHost(layout: layout)
        defer { Self.tearDown(browser, in: window) }
        let regular = Self.open(1, private: false, in: browser)
        let hidden = Self.open(3, private: true, in: browser)
        if way == .buttonOverPrivateList { browser.show(regular[0]) }
        await Self.settle(browser)
        if way == .buttonOverSwitcher || way == .buttonOverPrivateList {
            browser.presentGallery(source: "test")
            browser.tabsUI.galleryTabs?.setShowingPrivateTabs(true)
            browser.tabsUI.gallery?.showList(tick: false)
            await Self.settle(browser)
            try #require(browser.isShowingGallery)
        }
        try #require(browser.showsPrivateContent)
        // Only what the way out starts counts.
        browser.dropModeCrossfades()
        browser.view.layer.removeTransitions()
        Self.putUpShield(browser)

        if way == .regularTab { browser.show(regular[0]) } else { browser.leavePrivateFromLock() }

        #expect(!browser.showsPrivateContent && browser.privateLockUI.shield == nil && browser.isUnderPrivateShield)
        #expect(Motion.crossfadesAtOnce)
        Self.expectAtOnce(browser)
        let shown = Set((browser.duo.strip?.items ?? [:]).keys).union((browser.duo.sidebar?.items ?? [:]).keys)
        #expect(!shown.contains { id in hidden.contains { $0.id == id } }, "a private tab is still listed")
        // The tabs-changed pass, a turn later, runs while the shield still fades.
        await Self.settle(browser)
        Self.expectAtOnce(browser)
    }

    /// Gone at once (a return to the front), the rule still covers the tabs-changed pass after it.
    @Test func aShieldGoneAtOnceKeepsTheRuleForTheNextPass() async throws {
        let (browser, window) = try await Self.makeHost(layout: .above)
        defer { Self.tearDown(browser, in: window) }
        _ = Self.open(1, private: false, in: browser)
        await Self.settle(browser)
        Self.putUpShield(browser)
        browser.updatePrivateShield(animated: false)
        #expect(browser.privateLockUI.shield == nil && browser.isUnderPrivateShield)
    }

    /// A private tab that closes itself behind the lock (`window.close()`), the last one too.
    @Test(arguments: [1, 3], [TabLayout.above, .left])
    func aCloseUnderTheShieldChangesTheListsAtOnce(tabs: Int, layout: TabLayout) async throws {
        let (browser, window) = try await Self.makeHost(layout: layout)
        defer { Self.tearDown(browser, in: window) }
        let hidden = Self.open(tabs, private: true, in: browser)
        await Self.settle(browser)
        browser.dropModeCrossfades()
        browser.view.layer.removeTransitions()
        Self.putUpShield(browser)
        browser.closeTab(hidden[tabs - 1], offer: .undoOnly)
        Self.expectAtOnce(browser)
        #expect(browser.tabsUI.closeCovers.count == 0 && Self.pictures(in: window).isEmpty, "the close takes no picture")
        await Self.settle(browser)
        Self.expectAtOnce(browser)
        #expect(browser.tabsUI.closeCovers.count == 0 && Self.pictures(in: window).isEmpty, "nor in the pass after it")
    }

    /// What is over the page goes with it: a message, a crossfade already running.
    @Test func leavingClosesWhatIsOverThePage() async throws {
        let (browser, window) = try await Self.makeHost(layout: .above)
        defer { Self.tearDown(browser, in: window) }
        let regular = Self.open(1, private: false, in: browser)
        _ = Self.open(2, private: true, in: browser)
        await Self.settle(browser)
        browser.tabsUI.toast.show("Message")
        Self.putUpShield(browser)
        Motion.crossfade(browser.view, changes: {})
        try #require(!Self.transitions(in: browser.view.layer).isEmpty)
        browser.show(regular[0])
        #expect(browser.tabsUI.toast.isHidden)
        Self.expectAtOnce(browser)
        // One asked for while the shield fades takes its place at once.
        var changed = false
        Motion.crossfade(browser.view, changes: { changed = true })
        #expect(changed)
        Self.expectAtOnce(browser)
    }

    /// From the moment private is left until the shield is gone, no crossfade runs in any window;
    /// then they are back.
    @Test(arguments: [false, true], [TabLayout.above, .left])
    func noCrossfadeRunsWhileTheShieldLeaves(reducesMotion: Bool, layout: TabLayout) async throws {
        Motion.debugReducesMotion = reducesMotion
        defer { Motion.debugReducesMotion = false }
        let (browser, window) = try await Self.makeHost(layout: layout)
        defer { Self.tearDown(browser, in: window) }
        let other = Self.makeOtherWindow()
        defer { other.isHidden = true }
        _ = Self.open(1, private: false, in: browser)
        _ = Self.open(3, private: true, in: browser)
        await Self.settle(browser)
        Self.putUpShield(browser)
        // The whole way: the regular tab, the lists and the search field.
        browser.leavePrivateFromLock()
        var checks = 0
        while browser.isUnderPrivateShield, checks < 500 {
            Motion.crossfade(other, changes: {})
            Motion.crossfadeMode(other, changes: {})
            #expect(Self.transitions(in: window.layer).isEmpty && Self.transitions(in: other.layer).isEmpty)
            checks += 1
            // The interval of a bounded poll: the end of the shield's fade is not reported.
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(checks > 1 && !browser.isUnderPrivateShield)
        try await Self.expectCrossfadesAreBack(in: other)
    }

    /// The main thread is busy for longer than the shield takes to leave: the rule still covers the
    /// work after it.
    @Test(arguments: [TabLayout.above, .left])
    func aBusyMainThreadDoesNotEndTheRuleEarly(layout: TabLayout) async throws {
        let (browser, window) = try await Self.makeHost(layout: layout)
        defer { Self.tearDown(browser, in: window) }
        let other = Self.makeOtherWindow()
        defer { other.isHidden = true }
        let regular = Self.open(1, private: false, in: browser)
        _ = Self.open(3, private: true, in: browser)
        await Self.settle(browser)
        browser.dropModeCrossfades()
        browser.view.layer.removeTransitions()
        Self.putUpShield(browser)
        browser.show(regular[0])
        let busyUntil = CACurrentMediaTime() + Motion.privateShieldLeaving + 0.2
        while CACurrentMediaTime() < busyUntil {}
        #expect(browser.isUnderPrivateShield && Motion.crossfadesAtOnce)
        browser.reloadTabLists()
        Self.expectAtOnce(browser)
        // The tabs-changed pass, in a later turn.
        await Self.settle(browser)
        Self.expectAtOnce(browser)
        try await Self.expectCrossfadesAreBack(in: other)
    }

    /// What can happen while the shield fades.
    enum Interruption: CaseIterable { case lockedAgain, leavesTheFront, windowCloses }

    @Test(arguments: Interruption.allCases)
    func crossfadesAlwaysComeBack(after interruption: Interruption) async throws {
        let other = Self.makeOtherWindow()
        defer { other.isHidden = true }
        do {
            let (browser, window) = try await Self.makeHost(layout: .above)
            let regular = Self.open(1, private: false, in: browser)
            let hidden = Self.open(2, private: true, in: browser)
            await Self.settle(browser)
            Self.putUpShield(browser)
            browser.show(regular[0])
            #expect(Motion.crossfadesAtOnce)
            switch interruption {
            case .lockedAgain:
                browser.show(hidden[0])
                Self.putUpShield(browser)
                await Self.settle(browser)
                browser.show(regular[0])
            case .leavesTheFront:
                browser.privateSceneWillResignActive()
                browser.privateSceneDidLeave()
                browser.privateSceneWillEnterForeground()
                browser.privateSceneDidBecomeActive()
            case .windowCloses:
                break
            }
            Self.tearDown(browser, in: window)
        }
        try await Self.expectCrossfadesAreBack(in: other)
    }

    /// Reader in the side pane never keeps an article of the other mode beside a page that still loads.
    @Test func theSidePaneReaderDropsAnArticleOfTheOtherMode() async throws {
        let (browser, window) = try await Self.makeHost(layout: .above)
        defer { Self.tearDown(browser, in: window) }
        let hidden = Self.open(1, private: true, in: browser)
        let reader = SidePaneReader(browser: browser)
        browser.view.addSubview(reader.view)
        reader.presenter.prepare(
            pool: browser.session.pool, isPrivate: true, profile: hidden[0].profileID, in: reader.view, scrollDelegate: reader
        )
        reader.articleIsPrivate = true
        reader.dropArticleOfOtherMode()
        #expect(reader.presenter.isShowing, "an article of the page's own mode stays")
        _ = Self.open(1, private: false, in: browser)
        reader.pageDidChange()
        #expect(!reader.presenter.isShowing)
        reader.view.removeFromSuperview()
    }

    /// Find in the side pane keeps its query from page to page, but not out of private.
    @Test func theSidePaneFindDropsAPrivateQuery() async throws {
        let (browser, window) = try await Self.makeHost(layout: .above)
        defer { Self.tearDown(browser, in: window) }
        let find = SidePaneFind(browser: browser)
        find.loadViewIfNeeded()
        let regular = Self.open(2, private: false, in: browser)
        find.debugSearch("regular words")
        browser.show(regular[0])
        find.dropPrivateQuery()
        #expect(find.query == "regular words")
        let hidden = Self.open(2, private: true, in: browser)
        find.debugSearch("private words")
        browser.show(hidden[0])
        find.dropPrivateQuery()
        #expect(find.query == "private words")
        browser.show(regular[0])
        find.dropPrivateQuery()
        #expect(find.query.isEmpty)
    }

    enum SheetCase: CaseIterable { case button, privateListButton, regularTab, lastPageCloses, lastPageClosesInactive, arrivalOverPrivateList }

    /// A sheet over a private page or list (Share, the page sheet, Search Tabs) closes with it, at
    /// once. The test host has no window scene to finish a real presentation in, so the root says
    /// what it was asked; real sheets are in `PrivateLockTests` (`testLeavingClosesSearchTabs`, `testLeavingClosesTheShareSheet`).
    @Test(arguments: SheetCase.allCases)
    func leavingClosesASheetAtOnce(_ sheetCase: SheetCase) async throws {
        let root = SheetRoot()
        let (browser, window) = try await Self.makeHost(layout: .above, root: root)
        defer { Self.tearDown(browser, in: window) }
        let closes = sheetCase == .lastPageCloses || sheetCase == .lastPageClosesInactive
        let regular = closes ? [] : Self.open(1, private: false, in: browser)
        let hidden = Self.open(1, private: true, in: browser)
        let overList = sheetCase == .privateListButton || sheetCase == .arrivalOverPrivateList
        if overList {
            browser.show(regular[0])
            await Self.settle(browser)
            browser.presentGallery(source: "test")
            browser.tabsUI.galleryTabs?.setShowingPrivateTabs(true)
        }
        await Self.settle(browser)
        try #require(browser.showsPrivateContent)
        if closes { browser.session.stores.privateLock.hasPrivatePages = { false } }
        Self.putUpShield(browser)
        root.sheet = UIViewController()
        root.dismissals = []
        switch sheetCase {
        case .button, .privateListButton: browser.leavePrivateFromLock()
        case .regularTab: browser.show(regular[0])
        case .lastPageCloses: browser.closeTab(hidden[0], offer: .undoOnly)
        case .lastPageClosesInactive:
            browser.privateLockUI.isInactive = true
            browser.closeTab(hidden[0], offer: .undoOnly)
        case .arrivalOverPrivateList: _ = browser.arrivalTabContent()
        }
        #expect(root.sheet == nil && root.dismissals == [false])
    }

    /// A sheet that does not close when asked (it is still opening) stays hidden however often it
    /// refuses, and closes at the first chance. The next sheet is left alone.
    @Test func aSheetThatRefusesToCloseStaysHiddenAndIsAskedAgain() async throws {
        let root = SheetRoot()
        let (browser, window) = try await Self.makeHost(layout: .above, root: root)
        defer { Self.tearDown(browser, in: window) }
        let sheet = HeldSheet()
        root.sheet = sheet
        root.dismissals = []
        root.refusals = .max
        // Two quick tries, so the slow ones come soon.
        browser.closeSheetAtOnce(quickTries: 2)
        #expect(sheet.holder.isHidden && root.dismissals == [false])
        for _ in 0..<500 where root.dismissals.count < 6 {
            // The interval of a bounded poll for the retries.
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(root.dismissals.count >= 6 && root.sheet === sheet && sheet.holder.isHidden)

        root.refusals = 0
        for _ in 0..<500 where root.sheet != nil {
            // The interval of a bounded poll for the next try.
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(root.sheet == nil && sheet.holder.isHidden)
        #expect(root.dismissals.allSatisfy { !$0 })

        let asked = root.dismissals.count
        let next = HeldSheet()
        root.sheet = next
        // Longer than the time between two slow tries: nothing reports that there is none.
        try await Task.sleep(for: .milliseconds(700))
        #expect(root.sheet === next && !next.holder.isHidden && root.dismissals.count == asked)
        root.sheet = nil
    }

    /// The other windows' menu names a private page by its mode only, whether private is locked or not.
    @Test func theWindowsMenuNamesAPrivatePageByItsMode() {
        let url = URL(string: "https://example.invalid/page")!
        for title in ["A page", nil] {
            let page = TabEntry(url: url, title: title, isPrivate: true, createdAt: Date())
            #expect(BrowserViewController.windowTitle(showing: page) == String(localized: "Private Tab"))
        }
        #expect(BrowserViewController.windowTitle(showing: TabEntry(url: url, title: "A page", createdAt: Date())) == "A page")
    }

    enum ShieldEnd: CaseIterable {
        case active, unlock, button, privateListButton, newTab, focusSearch, search, showTabs, link
        case regularTab, lastPageCloses, lastPageClosesInactive, awayAndBack
    }

    /// While the shield is up the browser's own window draws nothing; it draws again in the turn the
    /// shield starts to leave, whichever way that is, and neither is animated.
    @Test(arguments: ShieldEnd.allCases)
    func theBrowsersWindowDrawsNothingWhileTheShieldIsUp(end: ShieldEnd) async throws {
        let (browser, window) = try await Self.makeHost(layout: .above)
        defer { Self.tearDown(browser, in: window) }
        let closes = end == .lastPageCloses || end == .lastPageClosesInactive
        let regular = closes ? [] : Self.open(1, private: false, in: browser)
        let hidden = Self.open(1, private: true, in: browser)
        let overList = end == .privateListButton || end == .link
        if overList { browser.show(regular[0]) }
        await Self.settle(browser)
        if overList {
            browser.presentGallery(source: "test")
            browser.tabsUI.galleryTabs?.setShowingPrivateTabs(true)
            browser.tabsUI.gallery?.showList(tick: false)
            await Self.settle(browser)
            try #require(browser.isShowingGallery)
            // Private was left for the regular page, so where the device can ask it is locked, and
            // its list came up under the locked screen. That goes with the last private page.
            #expect((window.alpha == 0) == (browser.privateLockUI.shield != nil))
            browser.session.stores.privateLock.hasPrivatePages = { false }
            try #require(!browser.session.stores.privateLock.isLocked)
        }
        try #require(browser.showsPrivateContent && browser.privateLockUI.shield == nil)
        #expect(window.alpha == 1 && !window.accessibilityElementsHidden)
        browser.session.stores.privateLock.hasPrivatePages = { !closes }
        // Also inside an animation, it is at once.
        UIView.animate(withDuration: 1) { Self.putUpShield(browser) }
        #expect(window.alpha == 0 && window.accessibilityElementsHidden && !Self.fades(window))
        // A change of the shield's look keeps it.
        browser.privateLockUI.isInactive = true
        browser.updatePrivateShield(animated: false)
        #expect(window.alpha == 0)
        browser.privateLockUI.isInactive = end == .lastPageClosesInactive || end == .awayAndBack

        let outside = PaneCause.late(browser.sidePaneUI.ticket(), door: "test")
        UIView.animate(withDuration: 1) {
            switch end {
            case .active: browser.privateSceneDidBecomeActive()
            case .unlock: browser.updatePrivateShield(animated: true)
            case .button, .privateListButton: browser.leavePrivateFromLock()
            case .newTab: browser.perform(.newTab, fromOutside: true, cause: outside)
            case .focusSearch: browser.perform(.focusSearch, fromOutside: true, cause: outside)
            case .search: browser.perform(.search("words"), fromOutside: true, cause: outside)
            case .showTabs: browser.perform(.showTabs, fromOutside: true, cause: outside)
            case .link: _ = browser.arrivalTabContent()
            case .regularTab: browser.show(regular[0])
            case .lastPageCloses: browser.closeTab(hidden[0], offer: .undoOnly)
            case .lastPageClosesInactive:
                browser.closeTab(hidden[0], offer: .undoOnly)
                browser.privateSceneDidBecomeActive()
            case .awayAndBack:
                browser.privateSceneDidLeave()
                browser.privateSceneWillEnterForeground()
                browser.privateSceneDidBecomeActive()
            }
        }
        // Some ways out end once the switcher or the closing tab has gone.
        for _ in 0..<300 where browser.privateLockUI.shield != nil {
            #expect(window.alpha == 0)
            // The interval of a bounded poll: the end of the switcher's fade is not reported.
            try await Task.sleep(for: .milliseconds(10))
        }
        if browser.privateLockUI.shield != nil {
            // A command that stays in private keeps the shield, and an unlock ends it.
            #expect(browser.showsPrivateContent && window.alpha == 0)
            browser.updatePrivateShield(animated: true)
        }
        #expect(browser.privateLockUI.shield == nil && window.alpha == 1 && !window.accessibilityElementsHidden && !Self.fades(window))
    }

    enum CoverEnd: CaseIterable { case active, leave, lastPageCloses, backgroundAndBack }

    /// The cover the app puts up itself, in a window of its own, gives the browser's window back.
    @Test(arguments: CoverEnd.allCases)
    func theAppsOwnCoverGivesTheWindowBack(end: CoverEnd) async throws {
        let (browser, window) = try await Self.makeHost(layout: .above)
        defer { Self.tearDown(browser, in: window) }
        try #require(window.windowScene != nil)
        let regular = Self.open(1, private: false, in: browser)
        let hidden = Self.open(1, private: true, in: browser)
        await Self.settle(browser)
        // Not locked, whatever the device has.
        browser.session.stores.privateLock.hasPrivatePages = { false }
        browser.privateSceneWillResignActive()
        let cover = try #require(browser.privateLockUI.window)
        #expect(browser.privateLockUI.shield?.look == .cover && !cover.isHidden && cover.alpha == 1)
        #expect(window.alpha == 0 && window.accessibilityElementsHidden)
        switch end {
        case .active: break
        case .leave: browser.show(regular[0])
        case .lastPageCloses: browser.closeTab(hidden[0], offer: .undoOnly)
        case .backgroundAndBack:
            browser.privateSceneDidLeave()
            browser.privateSceneWillEnterForeground()
            #expect(window.alpha == 0)
        }
        browser.privateSceneDidBecomeActive()
        #expect(browser.privateLockUI.shield == nil && window.alpha == 1 && !window.accessibilityElementsHidden)
        for _ in 0..<300 where !cover.isHidden {
            // The interval of a bounded poll: the end of the cover's fade is not reported.
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(cover.isHidden && window.alpha == 1)
    }

    /// One lock for two windows: it hides both, and opening it gives both back.
    @Test(.enabled { await MainActor.run { DeviceOwner.shared.availability().canAsk } })
    func oneLockHidesAndGivesBackBothWindows() async throws {
        let (browser, window) = try await Self.makeHost(layout: .above)
        defer { Self.tearDown(browser, in: window) }
        let lock = browser.session.stores.privateLock
        let (second, secondWindow) = try await Self.makeHost(layout: .above, stores: browser.session.stores)
        defer { Self.tearDown(second, in: secondWindow) }
        for host in [browser, second] { _ = Self.open(1, private: true, in: host) }
        await Self.settle(browser)
        await Self.settle(second)
        var hasPages = true
        lock.hasPrivatePages = { hasPages }
        for host in [browser, second] {
            host.privateSceneWillResignActive()
            host.privateSceneDidLeave()
        }
        // The lock closes in the next turn, once no window shows private.
        await Self.settle(browser)
        #expect(lock.isLocked)
        for (host, its) in [(browser, window), (second, secondWindow)] {
            #expect(host.privateLockUI.shield?.look == .locked && its.alpha == 0 && its.accessibilityElementsHidden)
        }
        // It opens in every window at once.
        hasPages = false
        #expect(!lock.isLocked)
        for host in [browser, second] { host.privateSceneDidBecomeActive() }
        for (host, its) in [(browser, window), (second, secondWindow)] {
            #expect(host.privateLockUI.shield == nil && its.alpha == 1 && !its.accessibilityElementsHidden)
        }
    }

    /// The window that is hidden is always the one the browser is in, and no other.
    @Test func onlyTheBrowsersOwnWindowIsHidden() async throws {
        let (browser, window) = try await Self.makeHost(layout: .above)
        defer { Self.tearDown(browser, in: window) }
        let (second, secondWindow) = try await Self.makeHost(layout: .above)
        defer { Self.tearDown(second, in: secondWindow) }
        _ = Self.open(1, private: false, in: second)
        _ = Self.open(1, private: true, in: browser)
        await Self.settle(browser)
        Self.putUpShield(browser)
        second.privateSceneWillResignActive()
        #expect(window.alpha == 0 && secondWindow.alpha == 1)
        second.privateSceneDidBecomeActive()
        #expect(window.alpha == 0 && secondWindow.alpha == 1)
        // In another window, the first draws again.
        let other = Self.makeOtherWindow()
        defer { other.isHidden = true }
        browser.privateLockUI.browserWindow = other
        #expect(window.alpha == 1 && other.alpha == 0)
        browser.privateLockUI.browserWindow = nil
        #expect(other.alpha == 1)
        browser.privateLockUI.shield = nil
    }

    /// Inactive with the page still on screen (Control Center, a system alert), in a window of the
    /// open Duo's size: the cover is up at once, and goes with nothing asked.
    @Test func goingInactiveCoversAndGivesBack() async throws {
        let (browser, window) = try await Self.makeHost(layout: .above, size: CGSize(width: 951, height: 669))
        defer { Self.tearDown(browser, in: window) }
        let tab = try #require(Self.open(1, private: true, in: browser).first)
        await Self.settle(browser)
        try #require(browser.privateLockUI.shield == nil && window.alpha == 1)
        browser.privateSceneWillResignActive()
        #expect(browser.privateLockUI.shield?.look == .cover)
        #expect(window.alpha == 0 && window.accessibilityElementsHidden)
        browser.privateSceneDidBecomeActive()
        #expect(browser.privateLockUI.shield == nil)
        #expect(window.alpha == 1 && !window.accessibilityElementsHidden)
        #expect(!browser.session.stores.privateLock.isLocked && !browser.privateLockUI.askedThisAppearance)
        #expect(browser.currentTab === tab)
    }

    /// The field being typed in keeps the keyboard under the cover (Control Center).
    @Test func theFieldKeepsTheKeyboardUnderTheCover() async throws {
        let (browser, window) = try await Self.makeHost(layout: .above)
        defer { Self.tearDown(browser, in: window) }
        _ = Self.open(1, private: true, in: browser)
        await Self.settle(browser)
        let field = UITextField(frame: CGRect(x: 0, y: 0, width: 100, height: 40))
        browser.view.addSubview(field)
        try #require(field.becomeFirstResponder())
        Self.putUpShield(browser)
        #expect(window.alpha == 0 && field.isFirstResponder)
        browser.privateSceneDidBecomeActive()
        #expect(window.alpha == 1 && field.isFirstResponder)
        field.removeFromSuperview()
    }

    /// An unlock leaves everything as it was.
    @Test func anUnlockKeepsWhatIsOverThePage() async throws {
        let (browser, window) = try await Self.makeHost(layout: .above)
        defer { Self.tearDown(browser, in: window) }
        _ = Self.open(2, private: true, in: browser)
        await Self.settle(browser)
        browser.session.stores.privateLock.hasPrivatePages = { true }
        browser.present(UIViewController(), animated: false)
        Self.putUpShield(browser)
        browser.updatePrivateShield(animated: true)
        #expect(browser.privateLockUI.shield == nil && browser.presentedViewController != nil)
        browser.dismiss(animated: false)
    }

    /// The app leaves the front: a tab row or sidebar on its way out goes at once.
    @Test func leavingTheFrontDropsALeavingTabList() async throws {
        let (browser, window) = try await Self.makeHost(layout: .above)
        defer { Self.tearDown(browser, in: window) }
        let picture = UIView()
        browser.view.addSubview(picture)
        browser.duo.leavingTabLists = [picture]
        browser.privateSceneWillResignActive()
        #expect(picture.superview == nil && browser.duo.leavingTabLists.isEmpty)
    }

    /// With no shield and no lock, a change of mode that does not fold keeps its crossfade.
    @Test func withNoShieldTheListsStillCrossfade() async throws {
        Motion.debugPlaysPaper = false
        defer { Motion.debugPlaysPaper = nil }
        let (browser, window) = try await Self.makeHost(layout: .above)
        defer { Self.tearDown(browser, in: window) }
        // Said outright: a simulator may answer as a device with a passcode.
        browser.privateLock.owner = DeviceOwner(arguments: ["-PlainPrivateLock", "noPasscode"])
        let regular = Self.open(1, private: false, in: browser)
        _ = Self.open(2, private: true, in: browser)
        await Self.settle(browser)
        browser.dropModeCrossfades()
        browser.view.layer.removeTransitions()
        browser.show(regular[0])
        let strip = try #require(browser.duo.strip)
        #expect(!Self.transitions(in: strip.view.layer).isEmpty)
    }

    // MARK: Checks

    private static func expectAtOnce(_ browser: BrowserViewController, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(browser.duo.leavingTabLists.isEmpty, sourceLocation: sourceLocation)
        #expect(!browser.view.subviews.contains { $0.tag == BrowserViewController.modeCoverTag }, sourceLocation: sourceLocation)
        #expect(!browser.panes.view.subviews.contains { $0.tag == BrowserViewController.panePictureTag }, sourceLocation: sourceLocation)
        for list in [browser.duo.strip?.view, browser.duo.sidebar?.view, browser.tabsUI.gallery?.view] {
            guard let list else { continue }
            #expect(transitions(in: list.layer).isEmpty, sourceLocation: sourceLocation)
        }
        #expect(!(browser.view.layer.animationKeys() ?? []).contains { browser.view.layer.animation(forKey: $0) is CATransition }, sourceLocation: sourceLocation)
    }

    private static func transitions(in layer: CALayer) -> [String] {
        (layer.animationKeys() ?? []).filter { layer.animation(forKey: $0) is CATransition }
            + (layer.sublayers ?? []).flatMap { transitions(in: $0) }
    }

    /// Every picture a `snapshotView` made that is still in `view`.
    private static func pictures(in view: UIView) -> [UIView] {
        (String(describing: type(of: view)).contains("Replicant") ? [view] : []) + view.subviews.flatMap { pictures(in: $0) }
    }

    private static func makeOtherWindow() -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        window.rootViewController = UIViewController()
        window.isHidden = false
        window.layoutIfNeeded()
        return window
    }

    /// The hold on crossfades is the app's, so one test's may still be on as the next starts.
    private static func waitForCrossfades() async throws {
        for _ in 0..<500 where Motion.crossfadesAtOnce {
            // The interval of a bounded poll: nothing reports it, the time passes.
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func expectCrossfadesAreBack(in window: UIWindow, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitForCrossfades()
        #expect(!Motion.crossfadesAtOnce, sourceLocation: sourceLocation)
        Motion.crossfade(window, changes: { window.rootViewController?.view.backgroundColor = .red })
        #expect(!transitions(in: window.layer).isEmpty, sourceLocation: sourceLocation)
    }

    private static func fades(_ window: UIWindow) -> Bool { !(window.layer.animationKeys() ?? []).isEmpty }

    private static func putUpShield(_ browser: BrowserViewController) {
        browser.privateLockUI.browserWindow = browser.view.window
        browser.privateLockUI.window = UIWindow()
        let shield = PrivateShield()
        shield.set(.locked, biometry: .none, tabCount: 1)
        browser.privateLockUI.shield = shield
    }

    private static func open(_ count: Int, private isPrivate: Bool, in browser: BrowserViewController) -> [Tab] {
        (0..<count).map { index in
            let tab = browser.session.tabs.newTab(url: URL(string: "https://example.invalid/\(index)")!, isPrivate: isPrivate)
            browser.show(tab)
            return tab
        }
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
    private static func makeHost(
        layout: TabLayout, root: UINavigationController? = nil, stores shared: AppStores? = nil,
        size: CGSize = CGSize(width: 1100, height: 800)
    ) async throws -> (browser: BrowserViewController, window: UIWindow) {
        try await waitForCrossfades()
        let database = try AppDatabase.inMemory()
        let stores = shared ?? AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let browser = BrowserViewController(
            session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
        )
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.traitOverrides.horizontalSizeClass = .regular
        window.traitOverrides.verticalSizeClass = .regular
        browser.traitOverrides.horizontalSizeClass = .regular
        browser.traitOverrides.verticalSizeClass = .regular
        root?.setNavigationBarHidden(true, animated: false)
        root?.setViewControllers([browser], animated: false)
        window.rootViewController = root ?? browser
        window.makeKeyAndVisible()
        window.updateTraitsIfNeeded()
        browser.updateTraitsIfNeeded()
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

/// A sheet with what holds it on screen, as UIKit makes for one that is presented.
private final class HeldSheet: UIViewController {
    private final class Holder: UIPresentationController {
        let view = UIView()
        override var containerView: UIView? { view }
    }

    private lazy var held = Holder(presentedViewController: self, presenting: nil)
    var holder: UIView { held.view }
    override var presentationController: UIPresentationController? { held }
}

/// A root that says a sheet is up, and how it was asked to close it.
private final class SheetRoot: UINavigationController {
    var sheet: UIViewController?
    var dismissals: [Bool] = []
    /// How many times it does not close.
    var refusals = 0
    override var presentedViewController: UIViewController? { sheet }
    override func dismiss(animated: Bool, completion: (() -> Void)? = nil) {
        dismissals.append(animated)
        guard refusals == 0 else { return refusals -= 1 }
        sheet = nil
        completion?()
    }
}

private extension CALayer {
    func removeTransitions() {
        for key in animationKeys() ?? [] where animation(forKey: key) is CATransition { removeAnimation(forKey: key) }
        for layer in sublayers ?? [] { layer.removeTransitions() }
    }
}
#endif
