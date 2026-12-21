#if canImport(UIKit)
import BrowserCore
import Foundation
@testable import ShellUI
import Storage
import Testing
@testable import WebEngine

/// A tab asked to load is not empty while the load waits to reach its web view: a launch's or a
/// return's first loads wait for the saved session cookies (`WebViewPool.holdForCookies`, up to
/// `EngineChoices.sessionCookiesWait`, seconds on a loaded Mac). Read as empty, it was taken for
/// an untouched tab: the debug seed dropped the first page's tab ("Close 1 Other Tab" with three
/// pages), New Private Tab or Reopen dropped the fallback with the address just typed in it, a
/// late launch made it the fallback that the next link reused, and a split's empty half with a
/// page on its way went when another tab was chosen. The tests hold the loads as the cookie
/// check does (`Slot.waitsForCookies`).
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

    /// The tab's web view, holding its loads as the session cookie check does.
    private func hold(_ tab: Tab, in engine: EngineTabs) throws -> WebViewPool.Slot {
        engine.pool.perform(in: tab) { _ in }
        let slot = try #require(engine.pool.slot(for: tab))
        slot.waitsForCookies = true
        return slot
    }

    /// The check settled: the held loads go out, as `holdForCookies` lets them.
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
        // WebKit publishes a load's address as it starts (`WKWebView.url`, in `load`).
        #expect(tab.url == page)
        #expect(!engine.isEmpty(tab.id))
    }

    /// A link from another app (the load that offers its redirects to apps) is asked for too.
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
    /// ask whether the tab on screen is still the untouched fallback; the seed's cleanup asks
    /// whether it is empty.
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

    /// A warm web view's empty page publishes an address of its own while the asked load waits:
    /// the load still goes out (it is known by its token, not by the address the tab shows).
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

    /// Over that address, a second load asked for replaces the waiting one, and Stop drops it.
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

    /// Two pages and the tab between them, as the user's split: `a` on screen with an empty half,
    /// `b` elsewhere.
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
