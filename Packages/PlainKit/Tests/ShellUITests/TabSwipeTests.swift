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

        browser.tabsUI.swipe.holdsEndForTests = true
        browser.tabsUI.swipe.switchTab(side: 1)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)
        #expect(browser.tabsUI.swipe.targetTabID == b.id)

        browser.closeTab(b, offer: .undoOnly)
        #expect(!browser.tabsUI.swipe.isSwitchingTabs)
        #expect(browser.tabsUI.swipe.targetTabID == nil)
        #expect(browser.currentTab === a)
        #expect(browser.session.tabs.selectedID == a.id)

        // The destination leaves the store before settlement without `closeTabs`: `finish(at:)`
        // refuses to hand over to it, and a queued step continues from the actual current tab.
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

        // A second Next queues behind it.
        browser.tabsUI.swipe.holdsEndForTests = true
        browser.tabsUI.swipe.releasesHoldOnQueueForTests = false
        browser.tabsUI.swipe.switchTab(side: 1)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)
        #expect(browser.tabsUI.swipe.targetTabID == b.id)

        browser.tabsUI.swipe.switchTab(side: 1)
        #expect(browser.currentTab === a)
        #expect(browser.tabsUI.swipe.targetTabID == b.id)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)

        // The queued Next is kept.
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

        // The visual slide ends, the queued press is kept, and the queue waits for the resize to
        // settle.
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

        // As a New Tab card's landing does (`openNewTabFromSwipe`), with the New Tab editing before
        // the queued Previous runs.
        browser.tabsUI.swipe.holdsEndForTests = true
        browser.tabsUI.swipe.switchTab(side: 1)
        browser.tabsUI.swipe.switchTab(side: -1)
        #expect(browser.currentTab === b)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)

        browser.openNewTabFromSwipe()
        let newTab = try #require(browser.currentTab)
        #expect(newTab !== a && newTab !== b)
        #expect(browser.tabsUI.swipe.isSwitchingTabs)
        // Without a window, `becomeFirstResponder()` returns false in `beginAddressEditing`.
        browser.applyEditingLayout(true, animated: false)
        #expect(browser.isEditingAddress)
        #expect(browser.pill.isEditing)

        await drainMainQueue()
        #expect(browser.currentTab === b)
        #expect(!browser.isEditingAddress)
        #expect(!browser.pill.isEditing)
        #expect(!browser.tabsUI.swipe.isSwitchingTabs)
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

        // Only after `currentTab` is B, so visible menus refresh against B rather than A.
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

        // The second Previous, at A, has no neighbour and is dropped.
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

        // B lands mid-queue before C finishes the switch.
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

    /// A call, Control Center or another gesture cancels it: only a finger let go switches tabs.
    @Test func aCancelledSwipeStaysOnTheTab() async throws {
        let browser = try makeBrowser()
        defer { browser.tabsUI.swipe.cancel() }
        let width = browser.webContainer.bounds.width
        #expect(width > 0)

        let a = browser.session.tabs.newTab()
        let b = browser.session.tabs.newTab()
        browser.show(a)
        #expect(browser.currentTab === a)

        browser.tabsUI.swipe.dragForTests(-width * 0.8, ended: false)
        for _ in 0..<50 {
            if !browser.tabsUI.swipe.isSwitchingTabs { break }
            await drainMainQueue()
        }
        #expect(!browser.tabsUI.swipe.isSwitchingTabs)
        #expect(browser.currentTab === a)
        #expect(browser.session.tabs.selectedID == a.id)

        // The same drag let go switches.
        browser.tabsUI.swipe.dragForTests(-width * 0.8, ended: true)
        for _ in 0..<50 {
            if !browser.tabsUI.swipe.isSwitchingTabs { break }
            await drainMainQueue()
        }
        #expect(browser.currentTab === b)
    }
}
#endif
