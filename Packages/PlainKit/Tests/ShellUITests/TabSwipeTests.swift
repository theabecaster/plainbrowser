#if canImport(UIKit) && DEBUG
import BrowserCore
import Foundation
@testable import ShellUI
import Storage
import Testing
import UIKit
import WebEngine

@MainActor @Suite struct TabSwipeTests {
    private func makeBrowser() throws -> BrowserViewController {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let sheets = FeatureSheets(addressBar: data)
        let browser = BrowserViewController(session: session, data: data, sheets: sheets, launch: .search, onLaunchReady: {})
        browser.loadViewIfNeeded()
        browser.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        browser.view.layoutIfNeeded()
        return browser
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @Test func aClosedDestinationStopsTheSlide() async throws {
        let browser = try makeBrowser()
        defer { browser.tabsUI.swipe.cancel() }
        #expect(browser.webContainer.bounds.width > 0)

        let a = browser.session.tabs.newTab()
        let b = browser.session.tabs.newTab()
        let c = browser.session.tabs.newTab()
        let d = browser.session.tabs.newTab()
        browser.show(a)
        #expect(browser.currentTab === a)

        // Closing the in-flight destination through closeTab cancels the slide immediately,
        // leaving the current tab on screen and never showing the closed tab.
        browser.tabsUI.swipe.holdsEndForTests = true
        browser.tabsUI.swipe.switchTab(side: 1)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)
        #expect(browser.tabsUI.swipe.targetTabID == b.id)

        browser.closeTab(b, offer: .undoOnly)
        #expect(!browser.tabsUI.swipe.isSwitchingTabs)
        #expect(browser.tabsUI.swipe.targetTabID == nil)
        #expect(browser.currentTab === a)
        #expect(browser.session.tabs.selectedID == a.id)

        // If the destination is removed from the store before settlement without going through
        // closeTabs, finish(at:) refuses to hand over to the closed tab, resets as stayed, and
        // lets a queued step continue from the actual current tab onto the remaining neighbour.
        browser.tabsUI.swipe.switchTab(side: 1)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)
        #expect(browser.tabsUI.swipe.targetTabID == c.id)

        browser.session.tabs.close([c.id])
        browser.tabsUI.swipe.switchTab(side: 1)
        #expect(browser.currentTab === a)
        #expect(browser.session.tabs.entry(c.id) == nil)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)

        await drainMainQueue()
        #expect(browser.currentTab === d)
        #expect(!browser.tabsUI.swipe.isSwitchingTabs)
    }

    @Test func previousTabShortcutQueuesDuringSlideFromFirstTab() async throws {
        let browser = try makeBrowser()
        defer { browser.tabsUI.swipe.cancel() }
        #expect(browser.webContainer.bounds.width > 0)

        let a = browser.session.tabs.newTab()
        let b = browser.session.tabs.newTab()
        let c = browser.session.tabs.newTab()
        browser.show(a)
        #expect(browser.currentTab === a)
        #expect(!browser.allowsShortcut(.previousTab))
        #expect(browser.allowsShortcut(.nextTab))
        #expect(browser.rules.menuPreviousTab == .dimmed)
        #expect(browser.rules.menuNextTab == .shown)

        browser.tabsUI.swipe.holdsEndForTests = true
        browser.tabsUI.swipe.switchTab(side: 1)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)
        #expect(browser.tabsUI.swipe.targetTabID == b.id)
        #expect(browser.allowsShortcut(.previousTab))
        #expect(browser.rules.menuPreviousTab == .shown)
        #expect(browser.rules.menuNextTab == .shown)

        browser.perform(.previousTab)
        #expect(browser.currentTab === b)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)

        await drainMainQueue()
        #expect(browser.currentTab === a)
        #expect(!browser.tabsUI.swipe.isSwitchingTabs)
        #expect(!browser.allowsShortcut(.previousTab))
        #expect(browser.rules.menuPreviousTab == .dimmed)
        #expect(browser.rules.menuNextTab == .shown)
        #expect(browser.session.tabs.entry(c.id) != nil)
    }

    @Test func closingTheDestinationKeepsTheQueuedPress() async throws {
        let browser = try makeBrowser()
        defer { browser.tabsUI.swipe.cancel() }
        #expect(browser.webContainer.bounds.width > 0)

        let a = browser.session.tabs.newTab()
        let b = browser.session.tabs.newTab()
        let c = browser.session.tabs.newTab()
        browser.show(a)
        #expect(browser.currentTab === a)

        // Hold the first slide before settlement while a second Next queues behind it.
        browser.tabsUI.swipe.holdsEndForTests = true
        browser.tabsUI.swipe.releasesHoldOnQueueForTests = false
        browser.tabsUI.swipe.switchTab(side: 1)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)
        #expect(browser.tabsUI.swipe.targetTabID == b.id)

        browser.tabsUI.swipe.switchTab(side: 1)
        #expect(browser.currentTab === a)
        #expect(browser.tabsUI.swipe.targetTabID == b.id)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)

        // Closing the in-flight destination ends the visual slide while keeping the queued Next,
        // which then advances from A to C once B is gone.
        browser.closeTab(b, offer: .undoOnly)
        #expect(browser.currentTab === a)
        #expect(browser.tabsUI.swipe.targetTabID == nil)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)

        await drainMainQueue()
        #expect(browser.currentTab === c)
        #expect(!browser.tabsUI.swipe.isSwitchingTabs)
    }

    @Test func aResizeKeepsTheQueuedPress() async throws {
        let browser = try makeBrowser()
        defer { browser.tabsUI.swipe.cancel() }
        #expect(browser.webContainer.bounds.width > 0)

        let a = browser.session.tabs.newTab()
        let b = browser.session.tabs.newTab()
        let c = browser.session.tabs.newTab()
        browser.show(a)
        #expect(browser.currentTab === a)

        browser.tabsUI.swipe.holdsEndForTests = true
        browser.tabsUI.swipe.releasesHoldOnQueueForTests = false
        browser.tabsUI.swipe.switchTab(side: 1)
        browser.tabsUI.swipe.switchTab(side: 1)
        #expect(browser.currentTab === a)
        #expect(browser.tabsUI.swipe.targetTabID == b.id)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)

        // Starting a window resize ends the visual slide without dropping the queued press, and
        // holds the queue until the resize completion settles.
        let generation = browser.beginWindowResize(to: CGSize(width: 844, height: 390))
        #expect(browser.tabsUI.swipe.targetTabID == nil)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)
        #expect(browser.currentTab === a)

        await drainMainQueue()
        #expect(browser.currentTab === a)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)

        browser.view.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
        browser.view.layoutIfNeeded()
        browser.endWindowResize(generation: generation)

        await drainMainQueue()
        #expect(browser.currentTab === b)
        #expect(!browser.tabsUI.swipe.isSwitchingTabs)
        #expect(browser.session.tabs.entry(c.id) != nil)
    }

    @Test func aQueuedStepAwayFromTheNewTabEndsEditing() async throws {
        let browser = try makeBrowser()
        defer { browser.tabsUI.swipe.cancel() }
        browser.endAddressEditing()
        #expect(!browser.isEditingAddress)

        let a = browser.session.tabs.newTab()
        let b = browser.session.tabs.newTab()
        browser.show(a)
        #expect(browser.currentTab === a)

        // Queue Previous behind a held switch, then hand off through openNewTabFromSwipe (as a New
        // Tab card landing does) and leave the New Tab editing before the queued Previous runs.
        browser.tabsUI.swipe.holdsEndForTests = true
        browser.tabsUI.swipe.switchTab(side: 1)
        browser.tabsUI.swipe.switchTab(side: -1)
        #expect(browser.currentTab === b)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)

        browser.openNewTabFromSwipe()
        let newTab = try #require(browser.currentTab)
        #expect(newTab !== a && newTab !== b)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)
        // Without a window, UITextField.becomeFirstResponder() returns false in beginAddressEditing;
        // set the editing layout directly to match an on-screen New Tab handoff.
        browser.applyEditingLayout(true, animated: false)
        #expect(browser.isEditingAddress)
        #expect(browser.pill.isEditing)

        await drainMainQueue()
        #expect(browser.currentTab === b)
        #expect(!browser.isEditingAddress)
        #expect(!browser.pill.isEditing)
        #expect(!browser.tabsUI.swipe.isSwitchingTabs)
    }

    /// A browser in a wide window (the Duo's inner screen) where a split can show.
    private func makeWideBrowser() throws -> (BrowserViewController, UIWindow) {
        let browser = try makeBrowser()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 950, height: 668))
        window.traitOverrides.horizontalSizeClass = .regular
        window.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = browser
        window.isHidden = false
        browser.view.frame = window.bounds
        browser.view.layoutIfNeeded()
        return (browser, window)
    }

    /// A swipe from a page to a tab of a split ends with every pane at rest: the pane the swipe
    /// moved is the one put back, even when the split's focus lands on the other pane.
    @Test func aSwitchIntoASplitLeavesNoPaneOffset() async throws {
        for focusOther in [false, true] {
            let (browser, window) = try makeWideBrowser()
            defer {
                browser.tabsUI.swipe.cancel()
                window.isHidden = true
            }
            #expect(browser.canSplit, "a split can show at 950 pt, regular")
            let a = browser.session.tabs.newTab()
            let b = browser.session.tabs.newTab()
            let c = browser.session.tabs.newTab()
            browser.show(b)
            browser.openInOtherPane(c, cause: .user)
            #expect(browser.isSplit)
            if focusOther { browser.show(c) }
            browser.view.layoutIfNeeded()
            browser.show(a)
            browser.view.layoutIfNeeded()
            let before = browser.currentTab

            browser.tabsUI.swipe.switchTab(side: browser.session.tabs.neighbours(of: a.id).next != nil ? 1 : -1)
            await drainMainQueue()
            #expect(!browser.tabsUI.swipe.isSwitchingTabs)
            #expect(browser.currentTab !== before, "the switch landed (focus other: \(focusOther))")
            for (index, slot) in browser.panes.slots.enumerated() {
                #expect(slot.container.transform == .identity, "pane \(index) is at rest (focus other: \(focusOther))")
            }
        }
    }

    @Test func aSwitchEndsReportedOnTheNewTab() async throws {
        let browser = try makeBrowser()
        defer { browser.tabsUI.swipe.cancel() }
        #expect(browser.webContainer.bounds.width > 0)

        let a = browser.session.tabs.newTab()
        let b = browser.session.tabs.newTab()
        browser.show(a)
        #expect(browser.currentTab === a)
        #expect(browser.rules.menuPreviousTab == .dimmed)
        #expect(browser.rules.menuNextTab == .shown)

        var reports: [(switching: Bool, tab: Tab?, previous: ControlVisibility, next: ControlVisibility)] = []
        browser.tabsUI.swipe.onSwitchReportedForTests = { switching in
            reports.append((switching, browser.currentTab, browser.rules.menuPreviousTab, browser.rules.menuNextTab))
        }
        defer { browser.tabsUI.swipe.onSwitchReportedForTests = nil }

        // A -> B with no queued presses: the switch-ended report must run only once, after
        // currentTab has been replaced by B, so visible menus refresh against B rather than A.
        browser.tabsUI.swipe.switchTab(side: 1)
        await drainMainQueue()

        #expect(browser.currentTab === b)
        #expect(browser.rules.menuPreviousTab == .shown)
        #expect(browser.rules.menuNextTab == .dimmed)
        #expect(!browser.tabsUI.swipe.isSwitchingTabs)
        #expect(reports.count == 2)
        #expect(reports.first?.switching == true)
        #expect(reports.last?.switching == false)
        #expect(reports.last?.tab === b)
        #expect(reports.last?.previous == .shown)
        #expect(reports.last?.next == .dimmed)
    }

    @Test func queuedPressesRunInOrder() async throws {
        let browser = try makeBrowser()
        defer { browser.tabsUI.swipe.cancel() }
        #expect(browser.webContainer.bounds.width > 0)

        let a = browser.session.tabs.newTab()
        let b = browser.session.tabs.newTab()
        let c = browser.session.tabs.newTab()
        browser.show(a)
        #expect(browser.currentTab === a)

        var handoffs: [UUID] = []
        browser.tabsUI.swipe.onHandoffForTests = { handoffs.append($0) }
        defer { browser.tabsUI.swipe.onHandoffForTests = nil }

        // Hold A -> B, then queue Previous, Previous, Next.
        browser.tabsUI.swipe.holdsEndForTests = true
        browser.tabsUI.swipe.switchTab(side: 1)
        #expect(browser.currentTab === a)
        #expect(browser.tabsUI.swipe.targetTabID == b.id)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)

        browser.tabsUI.swipe.switchTab(side: -1)
        browser.tabsUI.swipe.switchTab(side: -1)
        browser.tabsUI.swipe.switchTab(side: 1)
        #expect(browser.currentTab === b)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)

        // Queued steps: Previous from B lands on A, the second Previous at A has no neighbour and
        // is dropped, then Next runs A -> B.
        for _ in 0..<50 {
            if !browser.tabsUI.swipe.isSwitchingTabs { break }
            await drainMainQueue()
        }
        #expect(!browser.tabsUI.swipe.isSwitchingTabs)
        #expect(handoffs == [b.id, a.id, b.id])
        #expect(browser.currentTab === b)
        #expect(browser.rules.menuPreviousTab == .shown)
        #expect(browser.rules.menuNextTab == .shown)
        #expect(browser.session.tabs.entry(c.id) != nil)
    }

    @Test func repeatedQueuedPressesEachMove() async throws {
        let browser = try makeBrowser()
        defer { browser.tabsUI.swipe.cancel() }
        #expect(browser.webContainer.bounds.width > 0)

        let a = browser.session.tabs.newTab()
        let b = browser.session.tabs.newTab()
        let c = browser.session.tabs.newTab()
        let d = browser.session.tabs.newTab()
        browser.show(d)
        #expect(browser.currentTab === d)

        var handoffs: [UUID] = []
        browser.tabsUI.swipe.onHandoffForTests = { handoffs.append($0) }
        defer { browser.tabsUI.swipe.onHandoffForTests = nil }

        // Hold D -> C (Previous), then queue Previous, Previous.
        browser.tabsUI.swipe.holdsEndForTests = true
        browser.tabsUI.swipe.switchTab(side: -1)
        #expect(browser.currentTab === d)
        #expect(browser.tabsUI.swipe.targetTabID == c.id)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)

        browser.tabsUI.swipe.switchTab(side: -1)
        browser.tabsUI.swipe.switchTab(side: -1)
        #expect(browser.currentTab === c)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)

        for _ in 0..<50 {
            if !browser.tabsUI.swipe.isSwitchingTabs { break }
            await drainMainQueue()
        }
        #expect(!browser.tabsUI.swipe.isSwitchingTabs)
        #expect(handoffs == [c.id, b.id, a.id])
        #expect(browser.currentTab === a)
    }

    @Test func aMidQueueHandoffRefreshesTheMenu() async throws {
        let browser = try makeBrowser()
        defer { browser.tabsUI.swipe.cancel() }
        #expect(browser.webContainer.bounds.width > 0)

        let a = browser.session.tabs.newTab()
        let b = browser.session.tabs.newTab()
        let c = browser.session.tabs.newTab()
        browser.show(a)
        #expect(browser.currentTab === a)

        var refreshedTabs: [UUID] = []
        browser.onMenusRefreshedForTests = {
            if let id = browser.currentTab?.id { refreshedTabs.append(id) }
        }
        defer { browser.onMenusRefreshedForTests = nil }

        // Hold A -> B, then queue Next so B lands mid-queue before C finishes the switch.
        browser.tabsUI.swipe.holdsEndForTests = true
        browser.tabsUI.swipe.switchTab(side: 1)
        #expect(browser.currentTab === a)
        #expect(browser.tabsUI.swipe.targetTabID == b.id)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)

        browser.tabsUI.swipe.switchTab(side: 1)
        #expect(browser.currentTab === b)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)

        for _ in 0..<50 {
            if !browser.tabsUI.swipe.isSwitchingTabs { break }
            await drainMainQueue()
        }
        #expect(!browser.tabsUI.swipe.isSwitchingTabs)
        #expect(browser.currentTab === c)
        #expect(refreshedTabs == [a.id, b.id, c.id])
    }
}
#endif
