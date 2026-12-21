@testable import BrowserCore
import Foundation
import Testing

/// Tabs the user never opened must not pile up in the list (owner, TestFlight, 2026-12-18: "I open
/// the browser and there's a bunch of new tabs all over"), and no tab of the user's is ever lost on
/// the way. Each cause found in lane fix-phantom-new-tabs has a test here.
@MainActor
@Suite struct PhantomTabTests {
    let clock = TestClock()
    let persistence = RecordingPersistence()

    func makeStore() -> TabStore {
        let clock = clock
        return TabStore(persistence: persistence, now: { clock.now })
    }

    func url(_ name: String) -> URL { URL(string: "https://\(name).example/")! }

    // MARK: Cause 1: the fallback stayed behind as an empty tab

    /// The empty tab Plain made where the last tab closed (or at launch with none) stayed in the
    /// list as an ordinary empty tab once any other tab showed: a link from Messages, an archived
    /// tab, a link from another app, a summary's source. Nothing ever closed it (the archive pass
    /// skips empty tabs), so one more "New Tab" was written down each time.
    @Test func aTabOpenedOverTheFallbackTakesItsPlace() {
        let store = makeStore()
        let window = store.windows[0].id
        let fallback = store.openFallback(in: window, private: false)
        let b = store.open(url("b"))
        #expect(store.windows[0].tabIDs == [b], "the fallback goes, as it does for New Tab and arriving content")
        #expect(store.tabs[fallback] == nil)
        #expect(store.recentlyClosed.isEmpty, "nothing to reopen: it held nothing")
        #expect(persistence.lastSession?.tabs.map(\.id) == [b])
    }

    @Test func anArchivedTabRestoredOverTheFallbackTakesItsPlace() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let fallback = store.openFallback(in: window, private: false)
        let archived = TabEntry(url: url("old"), title: "Old", createdAt: clock.now)
        let restored = try #require(store.restoreArchived(archived))
        #expect(store.windows[0].tabIDs == [restored])
        #expect(store.tabs[fallback] == nil)
        #expect(persistence.lastSession?.tabs.map(\.id) == [restored])
    }

    /// A tab opened behind the fallback leaves it on screen; it goes when the user picks that tab.
    @Test func aBackgroundTabLeavesTheFallbackUntilItShows() {
        let store = makeStore()
        let window = store.windows[0].id
        let fallback = store.openFallback(in: window, private: false)
        let b = store.open(url("b"), inBackground: true)
        #expect(store.windows[0].tabIDs == [fallback, b])
        #expect(store.isFallback(fallback))
        store.select(b)
        #expect(store.windows[0].tabIDs == [b])
    }

    /// Guard: the user's own empty tab (New Tab) is a tab like any other (principle 7) and stays.
    @Test func anEmptyTabTheUserOpenedStays() {
        let store = makeStore()
        let a = store.open(url("a"))
        let empty = store.open()
        let b = store.open(url("b"))
        #expect(store.windows[0].tabIDs == [a, empty, b])
    }

    /// Guard: a fallback asked to load something (a restore, the saved cookies) is the user's
    /// page on its way: it stays when another tab shows.
    @Test func aFallbackWithALoadWaitingStays() {
        let store = makeStore()
        let window = store.windows[0].id
        let fallback = store.openFallback(in: window, private: false)
        store.isLoadWaiting = { $0 == fallback }
        let b = store.open(url("b"))
        #expect(store.windows[0].tabIDs == [fallback, b])
    }

    /// Guard: a fallback whose engine tab already shows or loads a page (its address reaches the
    /// store a turn later) is the user's page: it stays.
    @Test func aFallbackTheEngineFilledStays() {
        let store = makeStore()
        let window = store.windows[0].id
        let fallback = store.openFallback(in: window, private: false)
        store.holdsContent = { $0 == fallback }
        let b = store.open(url("b"))
        #expect(store.windows[0].tabIDs == [fallback, b])
    }

    /// Guard: the other mode's tabs never take the fallback away.
    @Test func aPrivateTabLeavesTheRegularFallback() {
        let store = makeStore()
        let window = store.windows[0].id
        let fallback = store.openFallback(in: window, private: false)
        let p = store.open(url("p"), isPrivate: true)
        #expect(store.windows[0].tabIDs == [fallback])
        #expect(store.windows[0].privateTabIDs == [p])
        #expect(store.isFallback(fallback))
    }

    // MARK: Cause 2: a gone window's empty tabs joined the first window

    /// A window whose scene is gone for good (the Duo's second window after Plain was swiped
    /// away, or a scene the system made new) joins the first scene's window at launch. Its empty
    /// tab (the fallback of a New Window opened empty) came along and showed up as a New Tab
    /// nobody opened in the window that took it.
    @Test func mergingAWindowLeavesItsEmptyTabsBehind() {
        let store = makeStore()
        let first = store.windows[0].id
        let a = store.open(url("a"), in: first)
        let second = store.addWindow()
        let empty = store.openFallback(in: second, private: false)
        let b = store.open(url("b"), in: second, inBackground: true)
        store.mergeWindow(second, into: first)
        #expect(store.windows.map(\.id) == [first])
        #expect(store.windows[0].tabIDs == [a, b], "every page comes along, the empty tab does not")
        #expect(store.tabs[empty] == nil)
        #expect(store.windowID(of: b) == first)
        #expect(persistence.lastSession?.tabs.map(\.id) == [a, b])
    }

    /// Guard: an empty tab the user opened there comes along (an idle one leaves with the
    /// archive pass, not here), and so does a pinned one.
    @Test func mergingAWindowKeepsTheUsersOwnEmptyTabs() {
        let store = makeStore()
        let first = store.windows[0].id
        let a = store.open(url("a"), in: first)
        let second = store.addWindow()
        let empty = store.open(in: second)
        let pinned = store.open(in: second, inBackground: true)
        store.setPinned(true, for: pinned)
        store.mergeWindow(second, into: first)
        #expect(Set(store.windows[0].tabIDs) == [a, empty, pinned])
    }

    // MARK: Cause 3: empty tabs never left

    /// The archive pass left every empty tab open (archived, it would bring nothing back), so
    /// empty tabs from any source stayed forever, while the pages around them went to the
    /// archive. An empty tab idle for the archive interval now closes with no trace in that pass.
    @Test func theArchivePassClosesIdleEmptyTabs() {
        let store = makeStore()
        let window = store.windows[0].id
        let idleEmpty = store.open(inBackground: true)
        let idlePage = store.open(url("idle"), inBackground: true)
        let shownEmpty = store.open()
        clock.advance(ArchiveAfter.oneDay.interval! + 1)
        let freshEmpty = store.open(inBackground: true)
        let privateEmpty = store.open(inBackground: true, isPrivate: true)

        #expect(store.closeIdleEmptyTabs(after: .never).isEmpty, "Never archives nothing, and closes nothing")
        let closed = store.closeIdleEmptyTabs(after: .oneDay)
        #expect(closed == [idleEmpty])
        #expect(store.windows[0].tabIDs == [idlePage, shownEmpty, freshEmpty], "pages wait for the archive; it never closes one")
        #expect(store.windows[0].privateTabIDs == [privateEmpty])
        #expect(store.selectedTabID(in: window) == shownEmpty, "the empty tab on screen stays")
        #expect(store.recentlyClosed.isEmpty)
        #expect(persistence.lastSession?.tabs.contains { $0.id == idleEmpty } == false)
    }

    /// Guard: a pinned empty tab, one in use, one with a load waiting or with a page its engine
    /// tab holds stays, and so does a split's empty half.
    @Test func theArchivePassKeepsEmptyTabsThatAreHeld() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let pinned = store.open(inBackground: true)
        store.setPinned(true, for: pinned)
        let waiting = store.open(inBackground: true)
        let busy = store.open(inBackground: true)
        let filled = store.open(inBackground: true)
        let page = store.open(url("page"))
        store.split(window, showing: nil)
        let half = try #require(store.windows[0].panes[1])
        // The split parks: a page shows alone, the split stays a pair off screen.
        store.focusPane(0, in: window)
        store.open(url("shown"))
        #expect(store.windows[0].split(of: half) != nil)
        #expect(!store.visibleTabIDs.contains(half))
        clock.advance(ArchiveAfter.oneDay.interval! + 1)
        store.isLoadWaiting = { $0 == waiting }
        store.isTabInUse = { $0 == busy }
        store.holdsContent = { $0 == filled }
        #expect(store.closeIdleEmptyTabs(after: .oneDay).isEmpty)
        #expect(Set(store.windows[0].tabIDs).isSuperset(of: [pinned, waiting, busy, filled, page, half]))
    }
}
