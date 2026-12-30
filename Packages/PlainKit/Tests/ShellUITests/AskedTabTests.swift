#if canImport(UIKit)
import BrowserCore
import Foundation
@testable import ShellUI
import Storage
import Testing
@testable import WebEngine

/// A launch's or a return's first loads wait for the saved session cookies
/// (`WebViewPool.holdForCookies`), seconds on a loaded Mac. A tab read as empty meanwhile would be
/// dropped or reused as an untouched one. The tests hold the loads as the cookie check does
/// (`Slot.waitsForCookies`).
@MainActor @Suite(.timeLimit(.minutes(1))) struct AskedTabTests {
    private let page = URL(string: "https://example.invalid/asked")!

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

    private func hold(_ tab: Tab, in engine: EngineTabs) throws -> WebViewPool.Slot {
        engine.pool.perform(in: tab) { _ in }
        let slot = try #require(engine.pool.slot(for: tab))
        slot.waitsForCookies = true
        return slot
    }

    /// As `holdForCookies` lets them.
    private func release(_ slot: WebViewPool.Slot) {
        slot.waitsForCookies = false
        slot.runPendingAfterRestore()
    }

    @Test func aTabAskedToLoadIsNotEmptyWhileTheLoadWaits() async throws {
        let engine = try await makeEngine()
        let tab = engine.newTab()
        let slot = try hold(tab, in: engine)
        tab.load(page)
        #expect(tab.url == nil, "the load waits")
        #expect(!engine.isEmpty(tab.id))
        release(slot)
        // WebKit publishes a load's address as it starts.
        #expect(tab.url == page)
        #expect(!engine.isEmpty(tab.id))
    }

    /// The load that offers its redirects to apps.
    @Test func aLinkFromOutsideIsNotEmptyWhileItWaits() async throws {
        let engine = try await makeEngine()
        let tab = engine.newTab()
        let slot = try hold(tab, in: engine)
        tab.loadFromOutside(page, closesTabOnHandoff: false)
        #expect(!engine.isEmpty(tab.id))
        release(slot)
        #expect(tab.url == page)
    }

    /// New Private Tab, Reopen Closed Tab, an arriving link and the launch's fallback marking all
    /// ask this; the seed's cleanup asks whether the tab is empty.
    @Test func theFallbackAskedToLoadIsNoLongerUntouched() async throws {
        let engine = try await makeEngine()
        let fallback = engine.newFallbackTab(isPrivate: false)
        let slot = try hold(fallback, in: engine)
        fallback.load(page)
        #expect(!engine.isEmpty(fallback.id))
        #expect(!engine.isFallback(fallback.id))
        #expect(engine.loneFallback(private: false) == nil)
        #expect(engine.userTabCount(private: false) == 1, "the list holds a tab of the user's")
        release(slot)
    }

    @Test func aStopBeforeTheLoadWentOutLeavesTheFallbackAsItWas() async throws {
        let engine = try await makeEngine()
        let fallback = engine.newFallbackTab(isPrivate: false)
        let slot = try hold(fallback, in: engine)
        fallback.load(page)
        fallback.stopLoading()
        #expect(engine.isEmpty(fallback.id))
        #expect(engine.isFallback(fallback.id))
        release(slot)
        #expect(engine.pool.existingWebView(for: fallback)?.url == nil, "Stop dropped the waiting load")
        #expect(fallback.url == nil)
    }

    @Test func aSplitsEmptyHalfWithAPageOnItsWayStaysWhenAnotherTabIsChosen() async throws {
        let engine = try await makeEngine()
        let (a, b, half) = try splitWithEmptyHalf(in: engine)
        let slot = try hold(half, in: engine)
        half.load(page)
        engine.store.select(b.id)
        #expect(engine.store.tabs[half.id] != nil, "the half with a page on its way is the user's tab")
        #expect(engine.store.windows[0].splits.map(\.tabs) == [[a.id, half.id]])
        release(slot)
    }

    @Test func aSplitsEmptyHalfStoppedBeforeItsLoadWentOutIsUntouchedAgain() async throws {
        let engine = try await makeEngine()
        let (a, b, half) = try splitWithEmptyHalf(in: engine)
        let slot = try hold(half, in: engine)
        half.load(page)
        half.stopLoading()
        engine.store.select(b.id)
        #expect(engine.store.tabs[half.id] == nil, "the untouched half goes")
        #expect(engine.store.windows[0].splits.map(\.tabs) == [[a.id, b.id]])
        release(slot)
    }

    /// The warm page publishes an address of its own: the waiting load is known by its token, not
    /// by the address the tab shows.
    @Test func theAskedLoadGoesOutWhateverAddressTheTabShowedMeanwhile() async throws {
        let engine = try await makeEngine()
        let tab = engine.newTab()
        let slot = try hold(tab, in: engine)
        tab.load(page)
        tab.set(\.url, URL(string: "about:blank")!)
        #expect(!engine.isEmpty(tab.id))
        release(slot)
        #expect(engine.pool.existingWebView(for: tab)?.url == page)
    }

    @Test func aLoadAskedOverAWaitingOneReplacesItAndStopDropsIt() async throws {
        let engine = try await makeEngine()
        let tab = engine.newTab()
        let slot = try hold(tab, in: engine)
        tab.load(page)
        tab.set(\.url, URL(string: "about:blank")!)
        tab.load(URL(string: "https://example.invalid/second")!)
        tab.stopLoading()
        release(slot)
        #expect(engine.pool.existingWebView(for: tab)?.url == nil, "neither load went out after Stop")
    }

    /// `a` on screen with an empty half, `b` elsewhere.
    private func splitWithEmptyHalf(in engine: EngineTabs) throws -> (Tab, Tab, Tab) {
        let store = engine.store
        let a = engine.newTab(url: URL(string: "https://example.invalid/a")!)
        let b = engine.newTab(url: URL(string: "https://example.invalid/b")!)
        store.select(a.id)
        store.split(store.windows[0].id, showing: nil)
        let halfID = try #require(store.windows[0].panes[1])
        #expect(store.emptyHalfTabIDs == [halfID])
        return (a, b, engine.tab(halfID))
    }
}
#endif
