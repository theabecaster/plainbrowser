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

        browser.tabsUI.swipe.holdsEndForTests = true
        browser.tabsUI.swipe.switchTab(side: 1)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)
        #expect(browser.tabsUI.swipe.targetTabID == b.id)
        #expect(browser.allowsShortcut(.previousTab))

        browser.perform(.previousTab)
        #expect(browser.currentTab === b)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)

        await drainMainQueue()
        #expect(browser.currentTab === a)
        #expect(!browser.tabsUI.swipe.isSwitchingTabs)
        #expect(!browser.allowsShortcut(.previousTab))
        #expect(browser.session.tabs.entry(c.id) != nil)
    }
}
#endif
