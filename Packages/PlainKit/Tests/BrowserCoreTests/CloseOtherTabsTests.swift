@testable import BrowserCore
import Foundation
import Testing

/// Close Other Tabs (docs/state-rules.md, "Closing a tab"; tab model F16): the rest of the tab's
/// own list goes as one batch, its split partner and pinned tabs stay, and nothing of the other
/// mode, another profile or another window is touched.
@MainActor
@Suite struct CloseOtherTabsTests {
    let clock = TestClock()
    let persistence = RecordingPersistence()

    func makeStore() -> TabStore {
        let clock = clock
        return TabStore(session: .empty, persistence: persistence, now: { clock.now })
    }

    func url(_ name: String) -> URL { URL(string: "https://\(name).example/")! }

    @Test func closesTheRestOfTheListAsOneBatchThatReopensWhole() {
        let store = makeStore()
        let window = store.windows[0].id
        let ids = ["a", "b", "c", "d"].map { store.open(url($0)) }
        #expect(store.otherTabs(closedByCloseOthersOn: ids[1]) == [ids[0], ids[2], ids[3]])
        let batches = store.recentlyClosed.count
        #expect(store.closeOtherTabs(keeping: ids[1]) == [ids[0], ids[2], ids[3]])
        #expect(store.tabs(in: window).map(\.id) == [ids[1]])
        #expect(store.recentlyClosed.count == batches + 1, "one batch")
        #expect(store.recentlyClosed.last?.tabs.count == 3)
        // d was on screen: the kept tab takes the window.
        #expect(store.windows[0].panes == [ids[1]])
        #expect(Set(store.reopenLastClosed()) == [ids[0], ids[2], ids[3]])
        #expect(store.tabs(in: window).map(\.id) == ids, "back in their places")
    }

    @Test func aTabOnScreenThatStaysKeepsTheWindow() {
        let store = makeStore()
        let ids = ["a", "b", "c"].map { store.open(url($0)) }
        store.select(ids[2])
        store.closeOtherTabs(keeping: ids[2])
        #expect(store.windows[0].panes == [ids[2]])
        // Off screen: from a card while c shows, the shown tab closes and the kept one shows.
        let d = store.open(url("d"))
        store.closeOtherTabs(keeping: ids[2])
        #expect(store.tabs[d] == nil)
        #expect(store.windows[0].panes == [ids[2]])
    }

    @Test func keepsTheOtherModeAndOtherProfiles() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let work = try #require(store.addProfile(named: "Work"))
        let a = store.open(url("a"))
        let b = store.open(url("b"))
        let w = store.open(url("w"), profile: work)
        let p1 = store.open(url("p1"), isPrivate: true)
        let p2 = store.open(url("p2"), isPrivate: true)
        store.select(a, pickingProfile: true)
        // Regular: only Personal's regular tabs.
        #expect(store.otherTabs(closedByCloseOthersOn: a) == [b])
        store.closeOtherTabs(keeping: a)
        #expect(store.tabs[w] != nil && store.tabs[p1] != nil && store.tabs[p2] != nil)
        // Private: only private tabs, and it leaves no batch (private never comes back).
        let batches = store.recentlyClosed.count
        #expect(store.otherTabs(closedByCloseOthersOn: p2) == [p1])
        store.closeOtherTabs(keeping: p2)
        #expect(store.tabs[p1] == nil)
        #expect(store.recentlyClosed.count == batches)
        #expect(store.tabs(in: window).map(\.id) == [a])
        #expect(store.tabs(in: window, profile: work).map(\.id) == [w])
        #expect(store.windows[0].panes == [a], "the regular tab on screen is untouched")
    }

    @Test func keepsTheSplitPartnerAndPinnedTabs() {
        let store = makeStore()
        let window = store.windows[0].id
        let ids = ["a", "b", "c", "d", "e"].map { store.open(url($0)) }
        store.select(ids[0])
        store.split(window, showing: ids[1])
        store.setPinned(true, for: ids[4])
        #expect(Set(store.tabsKept(byCloseOthersOn: ids[0])) == [ids[0], ids[1]])
        #expect(store.otherTabs(closedByCloseOthersOn: ids[0]) == [ids[2], ids[3]])
        store.closeOtherTabs(keeping: ids[0])
        #expect(Set(store.tabs(in: window).map(\.id)) == [ids[0], ids[1], ids[4]])
        #expect(store.windows[0].panes == [ids[0], ids[1]], "the split stays on screen whole")
        #expect(store.windows[0].splits.map(\.tabs) == [[ids[0], ids[1]]])
    }

    /// The entry's tabs stay (`TabStore.entry(of:)`): a split's empty half is kept with its page.
    @Test func keepsTheWholeEntryAnEmptyHalfToo() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a")), b = store.open(url("b"))
        store.select(a)
        store.split(window, showing: nil)
        let empty = try #require(store.windows[0].panes[1])
        #expect(Set(store.tabsKept(byCloseOthersOn: a)) == [a, empty])
        #expect(Set(store.tabsKept(byCloseOthersOn: empty)) == [a, empty])
        #expect(store.otherTabs(closedByCloseOthersOn: empty) == [b])
        store.closeOtherTabs(keeping: empty)
        #expect(store.windows[0].panes == [a, empty])
    }

    @Test func aParkedSplitKeptFromOffScreenComesBackWhole() {
        let store = makeStore()
        let window = store.windows[0].id
        let ids = ["a", "b", "c"].map { store.open(url($0)) }
        store.select(ids[0])
        store.split(window, showing: ids[1])
        store.select(ids[2])
        #expect(store.windows[0].panes == [ids[2]])
        store.closeOtherTabs(keeping: ids[1])
        #expect(store.tabs[ids[2]] == nil)
        #expect(store.windows[0].panes == [ids[0], ids[1]], "the kept split takes the window")
    }

    @Test func closesOnlyWhatWasConfirmed() {
        let store = makeStore()
        let ids = ["a", "b", "c"].map { store.open(url($0)) }
        let named = store.otherTabs(closedByCloseOthersOn: ids[0])
        // A tab opened while the question was up is not one the user agreed to close.
        let late = store.open(url("late"))
        store.closeOtherTabs(keeping: ids[0], confirmed: named)
        #expect(store.tabs[ids[1]] == nil && store.tabs[ids[2]] == nil)
        #expect(store.tabs[late] != nil)
    }

    @Test func anotherSplitAroundAPinnedHalfEndsAndThePinnedHalfStays() {
        let store = makeStore()
        let window = store.windows[0].id
        let ids = ["a", "b", "c"].map { store.open(url($0)) }
        store.select(ids[1])
        store.split(window, showing: ids[2])
        store.setPinned(true, for: ids[1])
        store.closeOtherTabs(keeping: ids[0])
        #expect(store.tabs[ids[2]] == nil)
        #expect(store.windows[0].panes == [ids[1]], "the pinned half on screen stays and takes the window")
        #expect(store.windows[0].splits.isEmpty)
    }

    @Test func neverTouchesAnotherWindow() {
        let store = makeStore()
        let first = store.windows[0].id
        let second = store.addWindow()
        let a = store.open(url("a"), in: first)
        _ = store.open(url("b"), in: first)
        let c = store.open(url("c"), in: second)
        store.closeOtherTabs(keeping: a)
        #expect(store.tabs(in: first).map(\.id) == [a])
        #expect(store.tabs(in: second).map(\.id) == [c])
    }

    @Test func nothingToCloseDoesNothing() {
        let store = makeStore()
        let a = store.open(url("a"))
        let batches = store.recentlyClosed.count
        #expect(store.otherTabs(closedByCloseOthersOn: a).isEmpty)
        #expect(store.closeOtherTabs(keeping: a).isEmpty)
        #expect(store.recentlyClosed.count == batches)
    }

    @Test func wording() {
        #expect(CloseOthersWording.title(count: 7, isPrivate: false) == "Close 7 Other Tabs")
        #expect(CloseOthersWording.title(count: 1, isPrivate: false) == "Close 1 Other Tab")
        #expect(CloseOthersWording.title(count: 3, isPrivate: true) == "Close 3 Other Private Tabs")
        #expect(CloseOthersWording.reopen(count: 7) == "Reopen 7 Tabs")
        #expect(CloseOthersWording.reopen(count: 1) == "Reopen Tab")
        #expect(!CloseOthersWording.asks(count: 1))
        #expect(CloseOthersWording.asks(count: 2))
    }

    @Test func theRuleAndTheKey() {
        var state = ChromeState()
        state.hasTab = true
        state.hasPage = true
        state.listCount = 2
        state.closableInList = 2
        #expect(!ControlRules(state).menuCloseOtherTabs)
        #expect(!ControlRules(state).allows(.closeOtherTabs))
        state.closableOthers = 1
        #expect(ControlRules(state).menuCloseOtherTabs)
        #expect(ControlRules(state).allows(.closeOtherTabs))
        #expect(KeyShortcut.closeOtherTabs.keys.contains { $0.input == "w" && $0.modifiers == [.command, .option] })
    }
}
