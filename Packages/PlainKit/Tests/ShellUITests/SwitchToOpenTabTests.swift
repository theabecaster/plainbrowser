#if canImport(UIKit)
import BrowserCore
import Foundation
@testable import ShellUI
import Storage
import Testing
import UIKit
@testable import WebEngine

/// Switching to an open tab from the address bar must tell the tab lists (strip, sidebar,
/// switcher) that the store's selection moved, and when the switch started from an untouched New
/// Tab, close that empty tab so it does not stay behind as the selected entry.
@MainActor @Suite(.timeLimit(.minutes(1))) struct SwitchToOpenTabTests {
    init() { MainHeartbeat.start() }

    private func makeEngine() async throws -> EngineTabs {
        let database = try AppDatabase.inMemory()
        let app = AppTabs(database: { database })
        let engine = EngineTabs(
            pool: WebViewPool(dataStore: .nonPersistent(), sessionCookies: { _ in nil }), app: app,
            database: { database }, tabStates: nil
        )
        _ = await engine.restoreSession()
        return engine
    }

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
        for _ in 0..<3 {
            await Task.yield()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    /// Notification pin: this is the test that fails without `EngineTabs.select`'s
    /// `scheduleChange()`, because moving selection from an empty tab fires no thumbnail or page
    /// observation for the outgoing tab.
    @Test func selectingAnotherTabTellsTheLists() async throws {
        let engine = try await makeEngine()
        let first = engine.newTab(url: URL(string: "https://example.invalid/a")!)
        let second = engine.newTab()
        await drainMainQueue()

        var changes = 0
        engine.onChange = { changes += 1 }
        #expect(engine.selectedID == second.id)

        // Selecting the already-selected tab leaves the store unchanged and schedules no reload.
        engine.select(second)
        await drainMainQueue()
        #expect(changes == 0)

        // Moving selection from an empty tab to another tab must notify the lists even though no
        // thumbnail or page observation fires for the outgoing empty tab.
        engine.select(first)
        await drainMainQueue()
        #expect(engine.selectedID == first.id)
        #expect(changes >= 1)

        let afterSwitch = changes
        engine.select(first)
        await drainMainQueue()
        #expect(changes == afterSwitch)
    }

    @Test func switchToOpenTabFromANewTabSelectsItAndClosesTheEmptyTab() async throws {
        let browser = try makeBrowser()
        let pageTab = browser.session.tabs.newTab(url: URL(string: "https://example.invalid/a")!)
        browser.show(pageTab)
        #expect(browser.currentTab?.id == pageTab.id)

        browser.openNewTab(private: false)
        let emptyTab = try #require(browser.currentTab)
        let emptyID = emptyTab.id
        #expect(emptyID != pageTab.id)
        #expect(browser.session.tabs.isEmpty(emptyID))

        let sideTabs = SideTabs(tabs: browser.session.tabs)
        sideTabs.host = browser
        let galleryTabs = GalleryTabs(tabs: browser.session.tabs)
        galleryTabs.host = browser
        #expect(sideTabs.focusedTabID == emptyID)
        #expect(galleryTabs.selectedTabID == emptyID)

        await drainMainQueue()
        var notifications = 0
        let previousOnChange = browser.session.tabs.onChange
        browser.session.tabs.onChange = {
            notifications += 1
            previousOnChange?()
        }
        defer { browser.session.tabs.onChange = previousOnChange }

        browser.switchToOpenTab(pageTab.id)
        await drainMainQueue()

        #expect(notifications >= 1)
        #expect(browser.session.tabs.selectedID == pageTab.id)
        #expect(browser.currentTab?.id == pageTab.id)
        #expect(browser.session.tabs.entry(emptyID) == nil)
        #expect(sideTabs.focusedTabID == pageTab.id)
        #expect(galleryTabs.selectedTabID == pageTab.id)
        #expect(sideTabs.tabs.map(\.id) == [pageTab.id])
        #expect(galleryTabs.tabs.map(\.id) == [pageTab.id])
    }

    @Test func switchToOpenTabFromAPageKeepsThatPage() async throws {
        let browser = try makeBrowser()
        let first = browser.session.tabs.newTab(url: URL(string: "https://example.invalid/a")!)
        let second = browser.session.tabs.newTab(url: URL(string: "https://example.invalid/b")!)
        browser.show(second)
        #expect(browser.currentTab?.id == second.id)
        #expect(!browser.session.tabs.isEmpty(second.id))

        let sideTabs = SideTabs(tabs: browser.session.tabs)
        sideTabs.host = browser
        let galleryTabs = GalleryTabs(tabs: browser.session.tabs)
        galleryTabs.host = browser
        #expect(sideTabs.focusedTabID == second.id)
        #expect(galleryTabs.selectedTabID == second.id)

        await drainMainQueue()
        var notifications = 0
        let previousOnChange = browser.session.tabs.onChange
        browser.session.tabs.onChange = {
            notifications += 1
            previousOnChange?()
        }
        defer { browser.session.tabs.onChange = previousOnChange }

        browser.switchToOpenTab(first.id)
        await drainMainQueue()

        #expect(notifications >= 1)
        #expect(browser.session.tabs.selectedID == first.id)
        #expect(browser.currentTab?.id == first.id)
        #expect(browser.session.tabs.entry(second.id) != nil)
        #expect(sideTabs.focusedTabID == first.id)
        #expect(galleryTabs.selectedTabID == first.id)
    }

    @Test func switchToOpenTabFromAnEmptySplitHalfKeepsTheSplit() async throws {
        let browser = try makeBrowser()
        let first = browser.session.tabs.newTab(url: URL(string: "https://example.invalid/a")!)
        let third = browser.session.tabs.newTab(url: URL(string: "https://example.invalid/c")!)
        browser.show(first)
        browser.session.tabs.split(showing: nil)

        let emptyHalfID = try #require(browser.session.tabs.selectedID)
        #expect(emptyHalfID != first.id && emptyHalfID != third.id)
        #expect(browser.session.tabs.isEmpty(emptyHalfID))
        #expect(browser.session.tabs.store.emptyHalfTabIDs.contains(emptyHalfID))
        #expect(browser.session.tabs.split(of: emptyHalfID)?.tabs == [first.id, emptyHalfID])

        browser.show(browser.session.tabs.tab(emptyHalfID))
        #expect(browser.currentTab?.id == emptyHalfID)

        await drainMainQueue()
        var notifications = 0
        let previousOnChange = browser.session.tabs.onChange
        browser.session.tabs.onChange = {
            notifications += 1
            previousOnChange?()
        }
        defer { browser.session.tabs.onChange = previousOnChange }

        browser.switchToOpenTab(third.id)
        await drainMainQueue()

        #expect(notifications >= 1)
        #expect(browser.session.tabs.selectedID == third.id)
        #expect(browser.currentTab?.id == third.id)
        // TabStore.show's empty-half branch sees an untouched empty half (`emptyHalfTabIDs`) in
        // the focused pane, `third` outside any split, and `canPair(first, third)`, so the store
        // itself puts `third` in that half's place and removes `emptyHalfID` with no trace.
        // `switchToOpenTab` skips `dropEmptyTab` for split halves and leaves the split a pair
        // containing `first` and `third`.
        #expect(browser.session.tabs.entry(emptyHalfID) == nil)
        #expect(browser.session.tabs.panes == [first.id, third.id])
        #expect(browser.session.tabs.focusedPane == 1)
        #expect(browser.session.tabs.split(of: third.id)?.tabs == [first.id, third.id])
        #expect(browser.session.tabs.store.recentlyClosed.isEmpty)
    }

    @Test func switchToOpenTabFromAPairedEmptyTabKeepsTheOffScreenSplit() async throws {
        let browser = try makeBrowser()
        let first = browser.session.tabs.newTab(url: URL(string: "https://example.invalid/a")!)
        let empty = browser.session.tabs.newTab()
        let third = browser.session.tabs.newTab(url: URL(string: "https://example.invalid/c")!)

        let paired = browser.session.tabs.pair(first.id, empty.id, focused: 1, show: true)
        #expect(paired)
        #expect(browser.session.tabs.isEmpty(empty.id))
        #expect(!browser.session.tabs.store.emptyHalfTabIDs.contains(empty.id))
        #expect(browser.session.tabs.split(of: empty.id)?.tabs == [first.id, empty.id])

        browser.show(empty)
        #expect(browser.currentTab?.id == empty.id)

        await drainMainQueue()
        var notifications = 0
        let previousOnChange = browser.session.tabs.onChange
        browser.session.tabs.onChange = {
            notifications += 1
            previousOnChange?()
        }
        defer { browser.session.tabs.onChange = previousOnChange }

        browser.switchToOpenTab(third.id)
        await drainMainQueue()

        #expect(notifications >= 1)
        #expect(browser.session.tabs.selectedID == third.id)
        #expect(browser.currentTab?.id == third.id)
        // A user's empty tab paired in a split is not in `emptyHalfTabIDs`, so TabStore.show shows
        // `third` alone and keeps `[first, empty]` as an off-screen pair; `switchToOpenTab` must
        // not drop `empty` or it would break that split.
        #expect(browser.session.tabs.panes == [third.id])
        #expect(browser.session.tabs.entry(empty.id) != nil)
        #expect(browser.session.tabs.split(of: empty.id)?.tabs == [first.id, empty.id])
    }
}
#endif
