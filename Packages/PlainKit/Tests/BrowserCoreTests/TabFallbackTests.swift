@testable import BrowserCore
import Foundation
import Testing

/// docs/state-rules.md, principle 1.
@MainActor
@Suite struct TabFallbackTests {
    let persistence = RecordingPersistence()

    func makeStore() -> TabStore {
        TabStore(persistence: persistence)
    }

    func url(_ name: String) -> URL { URL(string: "https://\(name).example/")! }

    @Test func theLastCloseLeavesAFallbackThatIsShown() {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a"))
        store.close(a)
        #expect(store.selectedTabID(in: window) == nil)
        let fallback = store.openFallback(in: window, private: false)
        #expect(store.selectedTabID(in: window) == fallback)
        #expect(store.isFallback(fallback))
        #expect(store.tabs[fallback]?.url == nil)
        #expect(persistence.lastSession?.windows[0].tabIDs == [fallback])
    }

    @Test func somethingLoadingInItMakesItTheUsers() {
        let store = makeStore()
        let fallback = store.openFallback(in: store.windows[0].id, private: false)
        store.updatePage(fallback, url: nil, title: "New Tab")
        #expect(store.isFallback(fallback), "a title alone is not a page")
        store.updatePage(fallback, url: url("a"), title: nil)
        #expect(!store.isFallback(fallback))
    }

    @Test func anotherTabOfItsListShownEndsIt() {
        let store = makeStore()
        let window = store.windows[0].id
        let fallback = store.openFallback(in: window, private: false)
        // A private tab is another list: the regular fallback stays one.
        _ = store.open(url("p"), isPrivate: true)
        #expect(store.isFallback(fallback))
        store.select(fallback)
        #expect(store.isFallback(fallback))
        let b = store.open(url("b"))
        #expect(!store.isFallback(fallback), "a regular tab of its list showed")
        #expect(store.tabs[fallback] == nil, "and took its place: no empty tab nobody opened is left behind")
        #expect(store.selectedTabID(in: window) == b)
    }

    @Test func aPrivateFallbackIsPrivateAndNeverWritten() {
        let store = makeStore()
        let fallback = store.openFallback(in: store.windows[0].id, private: true)
        #expect(store.tabs[fallback]?.isPrivate == true)
        #expect(store.isFallback(fallback))
        #expect(persistence.lastSession?.tabs.contains { $0.id == fallback } != true)
    }

    @Test func discardingItForgetsIt() {
        let store = makeStore()
        let fallback = store.openFallback(in: store.windows[0].id, private: false)
        store.discard(fallback)
        #expect(!store.isFallback(fallback))
        #expect(store.fallbackTabIDs.isEmpty)
    }

    /// Its fallback is all it holds, so the list counts none.
    @Test func theLastPrivateCloseLeavesNoPrivateTabs() {
        let store = makeStore()
        let window = store.windows[0].id
        _ = store.open(url("a"))
        let p = store.open(url("p"), isPrivate: true)
        store.close(p)
        let fallback = store.openFallback(in: window, private: true)
        #expect(store.loneFallback(in: window, private: true) == fallback)
        #expect(store.userTabCount(in: window, private: true) == 0)
        #expect(store.tabs(in: window, private: true).map(\.id) == [fallback], "the window still shows a tab")
        #expect(store.loneFallback(in: window, private: false) == nil)
        #expect(store.userTabCount(in: window, private: false) == 1)
    }

    @Test func theLastRegularCloseLeavesNoTabsBesidePrivateOnes() {
        let store = makeStore()
        let window = store.windows[0].id
        _ = store.open(url("p"), isPrivate: true)
        let a = store.open(url("a"))
        store.close(a)
        let fallback = store.openFallback(in: window, private: false)
        #expect(store.loneFallback(in: window, private: false) == fallback)
        #expect(store.userTabCount(in: window, private: false) == 0)
        #expect(store.userTabCount(in: window, private: true) == 1)
    }

    @Test func aFallbackWithCompanyOrAPageIsATab() {
        let store = makeStore()
        let window = store.windows[0].id
        let fallback = store.openFallback(in: window, private: true)
        // A tab of its list that shows instead takes its place (`PhantomTabTests`).
        let other = store.open(nil, inBackground: true, isPrivate: true)
        #expect(store.loneFallback(in: window, private: true) == nil)
        #expect(store.userTabCount(in: window, private: true) == 2)
        store.discard(other)
        let alone = store.openFallback(in: window, private: false)
        #expect(store.loneFallback(in: window, private: false) == alone)
        store.updatePage(alone, url: url("a"), title: nil)
        #expect(store.loneFallback(in: window, private: false) == nil)
        #expect(store.userTabCount(in: window, private: false) == 1)
        _ = fallback
    }

    @Test func onlyAnEmptyTabCanBeMarked() {
        let store = makeStore()
        let a = store.open(url("a"))
        store.markFallback(a)
        #expect(!store.isFallback(a))
        let empty = store.open()
        store.markFallback(empty)
        #expect(store.isFallback(empty))
    }
}
