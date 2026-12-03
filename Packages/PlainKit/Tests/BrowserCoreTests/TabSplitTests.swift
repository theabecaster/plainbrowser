@testable import BrowserCore
import Foundation
import Testing

/// Splits as pairs the store keeps (docs/research/split-tab-entry.md): two tabs on screen are a
/// split, the split stays while another tab shows, and one function keeps panes and splits in step.
@MainActor
@Suite struct TabSplitTests {
    let clock = TestClock()
    let persistence = RecordingPersistence()

    func makeStore(_ session: TabSession = .empty) -> TabStore {
        let clock = clock
        return TabStore(session: session, persistence: persistence, now: { clock.now })
    }

    func url(_ name: String) -> URL { URL(string: "https://\(name).example/")! }

    /// Tabs a, b, c, d in order with a | b on screen, b focused.
    func splitStore() -> (store: TabStore, window: WindowID, tabs: [TabID]) {
        let store = makeStore()
        let window = store.windows[0].id
        let ids = ["a", "b", "c", "d"].map { store.open(url($0)) }
        store.select(ids[0])
        store.split(window, showing: ids[1])
        return (store, window, ids)
    }

    // MARK: Forming, parking, returning

    @Test func twoTabsOnScreenAreASplit() {
        let (store, _, t) = splitStore()
        let window = store.windows[0]
        #expect(window.panes == [t[0], t[1]])
        #expect(window.splits.count == 1)
        #expect(window.splits[0].tabs == [t[0], t[1]])
        #expect(window.splits[0].focused == 1)
        #expect(window.shownSplit?.id == window.splits[0].id)
        #expect(window.split(of: t[1])?.id == window.splits[0].id)
        #expect(window.split(of: t[2]) == nil)
    }

    @Test func anotherTabShowsAloneAndTheSplitStays() {
        let (store, window, t) = splitStore()
        let split = store.windows[0].splits[0]
        store.select(t[2])
        #expect(store.windows[0].panes == [t[2]])
        #expect(store.windows[0].focusedPane == 0)
        #expect(store.windows[0].splits == [split], "the pair is kept, off screen")
        #expect(store.windows[0].shownSplit == nil)
        #expect(store.selectedTabID(in: window) == t[2])
    }

    @Test func choosingAHalfBringsTheSplitBackWithThatHalfFocused() {
        let (store, _, t) = splitStore()
        let id = store.windows[0].splits[0].id
        store.select(t[2])
        store.select(t[0])
        #expect(store.windows[0].panes == [t[0], t[1]])
        #expect(store.windows[0].focusedPane == 0)
        #expect(store.windows[0].splits.map(\.id) == [id], "the same split, not a new one")
        #expect(store.windows[0].splits[0].focused == 0)
        store.select(t[3])
        store.select(t[1])
        #expect(store.windows[0].panes == [t[0], t[1]])
        #expect(store.windows[0].focusedPane == 1)
    }

    @Test func aNewTabFromASplitIsATabOfItsOwn() {
        let (store, _, t) = splitStore()
        let new = store.open(url("new"))
        #expect(store.windows[0].panes == [new])
        #expect(store.windows[0].splits.map(\.tabs) == [[t[0], t[1]]])
    }

    @Test func aParkedSplitComesWholeIntoAWindowWithAStartPagePane() throws {
        let (store, window, t) = splitStore()
        store.select(t[2])
        store.split(window, showing: nil)
        let empty = try #require(store.windows[0].panes[1])
        #expect(store.windows[0].panes == [t[2], empty])
        #expect(store.tabs[empty]?.url == nil, "a split's empty pane is an empty tab (section 4)")
        // The focused pane is the empty one: the half does not pair with c, it brings its split.
        store.select(t[1])
        #expect(store.windows[0].panes == [t[0], t[1]])
        #expect(store.windows[0].splits.count == 2, "c and its empty half stay an entry")
    }

    @Test func aTabChosenIntoAStartPagePaneMakesASplit() {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a")), b = store.open(url("b"))
        store.select(a)
        store.split(window, showing: nil)
        store.select(b)
        #expect(store.windows[0].panes == [a, b])
        #expect(store.windows[0].splits.map(\.tabs) == [[a, b]])
    }

    @Test func severalSplitsLiveSideBySide() {
        let (store, window, t) = splitStore()
        store.select(t[2])
        store.split(window, showing: t[3])
        #expect(store.windows[0].panes == [t[2], t[3]])
        #expect(store.windows[0].splits.map(\.tabs) == [[t[0], t[1]], [t[2], t[3]]])
        store.select(t[0])
        #expect(store.windows[0].panes == [t[0], t[1]])
        #expect(store.windows[0].splits.count == 2)
    }

    @Test func splittingACurrentTabNeverTakesAHalfOfAnotherSplit() throws {
        let (store, window, t) = splitStore()
        store.select(t[2])
        // c moves to the new pane; pane 0 takes d, not a or b (they are a split).
        store.close(t[3])
        store.split(window, showing: t[2])
        let empty = try #require(store.windows[0].panes[0])
        #expect(store.windows[0].panes == [empty, t[2]], "an empty half, not a half of a or b's split")
        #expect(store.windows[0].splits.map(\.tabs) == [[t[0], t[1]], [empty, t[2]]])
    }

    // MARK: Replacing a half

    @Test func openInOtherPaneReplacesAHalfAndFreesTheOldOne() {
        let (store, _, t) = splitStore()
        // b is focused (pane 1): c goes into the other pane, pane 0.
        store.select(t[2], pane: 0)
        #expect(store.windows[0].panes == [t[2], t[1]])
        #expect(store.windows[0].splits.map(\.tabs) == [[t[2], t[1]]])
        #expect(store.windows[0].split(of: t[0]) == nil, "a is a tab of its own again")
    }

    @Test func aHalfOfAParkedSplitPutInAPaneLeavesItsOldSplit() {
        let (store, window, t) = splitStore()
        store.select(t[2])
        store.split(window, showing: t[0])
        #expect(store.windows[0].panes == [t[2], t[0]])
        #expect(store.windows[0].splits.map(\.tabs) == [[t[2], t[0]]])
        #expect(store.windows[0].split(of: t[1]) == nil)
    }

    // MARK: Ending a split

    @Test func closingAHalfEndsTheSplitAndTheOtherFillsTheWindow() {
        let (store, window, t) = splitStore()
        store.close(t[1])
        #expect(store.windows[0].panes == [t[0]])
        #expect(store.windows[0].focusedPane == 0)
        #expect(store.windows[0].splits.isEmpty)
        #expect(store.selectedTabID(in: window) == t[0])
    }

    @Test func closingTheUnfocusedHalfKeepsTheFocusedOne() {
        let (store, window, t) = splitStore()
        store.close(t[0])
        #expect(store.windows[0].panes == [t[1]])
        #expect(store.selectedTabID(in: window) == t[1])
        #expect(store.windows[0].splits.isEmpty)
    }

    @Test func closingAHalfOfAParkedSplitEndsIt() {
        let (store, _, t) = splitStore()
        store.select(t[2])
        store.close(t[0])
        #expect(store.windows[0].panes == [t[2]])
        #expect(store.windows[0].splits.isEmpty)
        store.select(t[1])
        #expect(store.windows[0].panes == [t[1]], "b is a tab of its own")
    }

    @Test func separateShowsTheFocusedTabAlone() {
        let (store, window, t) = splitStore()
        store.separate(store.windows[0].splits[0].id, in: window)
        #expect(store.windows[0].panes == [t[1]])
        #expect(store.windows[0].splits.isEmpty)
        #expect(store.windows[0].tabIDs == t, "both stay open, in place")
        store.select(t[0])
        #expect(store.windows[0].panes == [t[0]])
    }

    @Test func separatingAParkedSplitLeavesTheScreenAlone() {
        let (store, window, t) = splitStore()
        store.select(t[2])
        store.separate(store.windows[0].splits[0].id, in: window)
        #expect(store.windows[0].panes == [t[2]])
        #expect(store.windows[0].splits.isEmpty)
    }

    @Test func closePaneEndsTheSplit() {
        let (store, window, t) = splitStore()
        store.closePane(1, in: window)
        #expect(store.windows[0].panes == [t[0]])
        #expect(store.windows[0].splits.isEmpty, "or the remaining tab would bring it back")
        #expect(store.tabs[t[1]] != nil)
    }

    @Test func closingTheTabBeforeASplitHandsThePaneToTheWholeSplit() {
        let (store, _, t) = splitStore()
        // d, c, then a | b: closing c (shown alone) hands its pane to the next tab, a half.
        store.move(t[3], to: 0)
        store.move(t[2], to: 1)
        store.select(t[2])
        store.close(t[2])
        #expect(store.windows[0].panes == [t[0], t[1]])
    }

    @Test func aCloseNeverLeavesTwoStartPages() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a"))
        store.split(window, showing: nil)
        let empty = try #require(store.windows[0].panes[1])
        store.close(a)
        #expect(store.windows[0].panes == [empty], "the empty half fills the window")
        #expect(store.windows[0].focusedPane == 0)
        #expect(store.windows[0].splits.isEmpty)
    }

    @Test func anEmptyTabLeavingASplitTakesItsPaneToo() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a"))
        store.split(window, showing: nil)
        let half = try #require(store.windows[0].panes[1])
        let empty = store.open()
        #expect(store.windows[0].panes == [a, empty])
        #expect(store.tabs[half] == nil, "the untouched empty half went, as the empty pane did")
        store.discard(empty)
        #expect(store.windows[0].panes == [a], "no empty pane where the tab was")
    }

    // MARK: Swap and focus

    @Test func swapSidesSwapsPanesAndPlaces() {
        let (store, window, t) = splitStore()
        let id = store.windows[0].splits[0].id
        store.swapSplit(id, in: window)
        #expect(store.windows[0].panes == [t[1], t[0]])
        #expect(store.windows[0].focusedPane == 0, "the focus follows its tab")
        #expect(store.windows[0].splits[0].tabs == [t[1], t[0]])
        #expect(store.windows[0].splits[0].id == id)
        #expect(Array(store.windows[0].tabIDs.prefix(2)) == [t[1], t[0]], "left then right in the list too")
    }

    @Test func swapSidesOfAParkedSplit() {
        let (store, window, t) = splitStore()
        let id = store.windows[0].splits[0].id
        store.select(t[2])
        store.swapSplit(id, in: window)
        #expect(store.windows[0].panes == [t[2]])
        #expect(store.windows[0].splits[0].tabs == [t[1], t[0]])
        #expect(store.windows[0].splits[0].focused == 0)
        store.select(t[0])
        #expect(store.windows[0].panes == [t[1], t[0]])
        #expect(store.windows[0].focusedPane == 1)
    }

    @Test func focusIsRememberedForTheWayBack() {
        let (store, window, t) = splitStore()
        store.focusPane(0, in: window)
        #expect(store.windows[0].splits[0].focused == 0)
        store.select(t[2])
        #expect(store.windows[0].splits[0].focused == 0)
    }

    // MARK: Seating

    @Test func aSplitsTabsSitTogetherLeftThenRight() {
        let store = makeStore()
        let window = store.windows[0].id
        let ids = ["a", "b", "c", "d"].map { store.open(url($0)) }
        store.select(ids[0])
        store.split(window, showing: ids[3])
        #expect(store.windows[0].tabIDs == [ids[0], ids[3], ids[1], ids[2]])
        // A split from the later tab: at the place of the first of the two.
        store.select(ids[2])
        store.split(window, showing: ids[1])
        #expect(store.windows[0].tabIDs == [ids[0], ids[3], ids[2], ids[1]])
    }

    @Test func aPinnedHalfStaysWithThePinnedTabs() {
        let (store, window, t) = splitStore()
        store.setPinned(true, for: t[1])
        store.focusPane(0, in: window)
        #expect(store.windows[0].tabIDs == [t[1], t[0], t[2], t[3]], "pinned first; the pair is not forced together")
        #expect(store.windows[0].splits.map(\.tabs) == [[t[0], t[1]]])
    }

    @Test func movingASplitMovesBothTabs() {
        let (store, window, t) = splitStore()
        let id = store.windows[0].splits[0].id
        // a b c d: the entry goes after c (index 1 among c, d).
        store.moveSplit(id, in: window, to: 1, among: t)
        #expect(store.windows[0].tabIDs == [t[2], t[0], t[1], t[3]])
        store.moveSplit(id, in: window, to: 2, among: store.windows[0].tabIDs)
        #expect(store.windows[0].tabIDs == [t[2], t[3], t[0], t[1]])
        store.moveSplit(id, in: window, to: 0, among: store.windows[0].tabIDs)
        #expect(store.windows[0].tabIDs == [t[0], t[1], t[2], t[3]])
    }

    // MARK: Modes and profiles

    @Test func aSplitIsOneMode() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a"))
        let p = store.open(url("p"), isPrivate: true)
        store.split(window, showing: nil)
        let empty = try #require(store.windows[0].panes[1])
        store.select(a)
        #expect(store.windows[0].panes == [a], "a private and a regular page never share the screen")
        #expect(store.windows[0].splits.map(\.tabs) == [[p, empty]], "the private split stays a private entry")
        #expect(store.tabs[p] != nil)
    }

    @Test func aPrivateSplitParksWhenARegularTabShows() {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a"))
        let p = store.open(url("p"), isPrivate: true), q = store.open(url("q"), isPrivate: true)
        store.select(p)
        store.split(window, showing: q)
        #expect(store.windows[0].splits.map(\.tabs) == [[p, q]])
        store.select(a)
        #expect(store.windows[0].panes == [a])
        #expect(store.windows[0].splits.map(\.tabs) == [[p, q]])
        #expect(store.session.windows[0].splits.isEmpty)
        store.select(q)
        #expect(store.windows[0].panes == [p, q])
    }

    @Test func aSplitPairsTabsOfOneProfileOnly() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let work = try #require(store.addProfile(named: "Work"))
        let a = store.open(url("a")), b = store.open(url("b"), inBackground: true)
        let w = store.open(url("w"), inBackground: true, profile: work)
        #expect(!store.canPairWithShown(w, in: window), "D9: Open in Other Pane is not offered")
        #expect(store.canPairWithShown(b, in: window))
        store.split(window, showing: w)
        #expect(store.windows[0].panes == [a], "D9: no split, and the window keeps its profile (F14)")
        #expect(store.windows[0].splits.isEmpty)
        #expect(store.windows[0].tabIDs == [a, b, w], "tabs of two profiles are not moved together")
    }

    // MARK: Close All, reopen, windows

    @Test func closeAllEndsSplitsAndReopenBringsThemBack() {
        let (store, window, t) = splitStore()
        let id = store.windows[0].splits[0].id
        store.select(t[2])
        store.split(window, showing: t[3])
        store.closeAllTabs(in: window)
        #expect(store.windows[0].panes == [nil])
        #expect(store.windows[0].splits.isEmpty)
        #expect(Set(store.reopenLastClosed()) == Set(t))
        #expect(store.windows[0].panes == [t[2], t[3]], "the split that was on screen shows")
        #expect(store.windows[0].focusedPane == 1)
        #expect(Set(store.windows[0].splits.map(\.tabs)) == [[t[0], t[1]], [t[2], t[3]]])
        #expect(store.windows[0].splits.contains { $0.id == id }, "a parked split comes back too")
    }

    /// A parked split comes back from a closed batch with the half that was its own focus, not
    /// the left one (it had no pane focus to record).
    @Test func aParkedSplitReopensWithItsOwnFocusedHalf() {
        let (store, window, t) = splitStore()
        store.select(t[2])
        #expect(store.windows[0].splits[0].focused == 1, "parked with b focused")
        store.closeAllTabs(in: window)
        store.reopenLastClosed()
        #expect(store.windows[0].splits.first { $0.tabs == [t[0], t[1]] }?.focused == 1)
        #expect(store.windows[0].panes == [t[2]], "the tab on screen shows again, the split stays parked")
    }

    /// A parked split closed alone (Close Split on its entry) shows again with its focused half.
    @Test func aParkedSplitClosedAloneShowsAgainOnItsFocusedHalf() {
        let (store, window, t) = splitStore()
        store.focusPane(0, in: window)
        store.select(t[2])
        store.close([t[0], t[1]])
        store.reopenLastClosed()
        #expect(store.windows[0].panes == [t[0], t[1]])
        #expect(store.windows[0].focusedPane == 0, "a was its focus")
        store.focusPane(1, in: window)
        store.select(t[3])
        store.close([t[0], t[1]])
        store.reopenLastClosed()
        #expect(store.windows[0].panes == [t[0], t[1]])
        #expect(store.windows[0].focusedPane == 1, "b was its focus")
    }

    /// Private tabs opened before the saved session was read come back into the loaded store with
    /// their splits: the one on screen shows with its focused half, a parked one stays an entry.
    @Test func privateTabsOpenedBeforeTheSessionLoadsKeepTheirSplits() {
        let early = makeStore()
        let source = early.windows[0].id
        let p = ["p", "q", "r", "s"].map { early.open(url($0), isPrivate: true) }
        early.select(p[0])
        early.split(source, showing: p[1])
        early.focusPane(0, in: source)
        early.select(p[2])
        early.split(source, showing: p[3])
        #expect(early.windows[0].splits.count == 2)

        let loaded = makeStore()
        let window = loaded.windows[0].id
        let a = loaded.open(url("a"))
        loaded.adoptPrivateTabs(of: source, from: early, into: window)
        let restored = loaded.windows[0]
        #expect(restored.tabIDs == [a])
        #expect(restored.privateTabIDs == early.windows[0].privateTabIDs)
        #expect(Set(restored.splits.map(\.tabs)) == [[p[0], p[1]], [p[2], p[3]]])
        #expect(restored.splits.first { $0.tabs == [p[0], p[1]] }?.focused == 0, "the parked split keeps its focus")
        #expect(restored.panes == [p[2], p[3]], "the split on screen shows again")
        #expect(restored.focusedPane == 1)
    }

    @Test func closeAllKeepsAPinnedHalfOnScreen() {
        let (store, window, t) = splitStore()
        store.setPinned(true, for: t[0])
        store.closeAllTabs(in: window)
        #expect(store.windows[0].panes == [t[0]], "the pinned half stays where the user sees it")
        #expect(store.windows[0].splits.isEmpty)
        #expect(store.windows[0].tabIDs == [t[0]])
    }

    @Test func aHalfClosedAloneReopensAsATabOfItsOwn() {
        let (store, _, t) = splitStore()
        store.close(t[1])
        store.select(t[2])
        #expect(store.reopenLastClosed() == [t[1]])
        #expect(store.windows[0].panes == [t[1]])
        #expect(store.windows[0].splits.isEmpty)
    }

    @Test func reopeningATabNeverPairsItWithTheSplitOnScreen() {
        let store = makeStore()
        let window = store.windows[0].id
        let ids = ["a", "b", "c"].map { store.open(url($0)) }
        store.close(ids[2])
        store.select(ids[0])
        store.split(window, showing: ids[1])
        #expect(store.reopenLastClosed() == [ids[2]])
        #expect(store.windows[0].panes == [ids[2]])
        #expect(store.windows[0].splits.map(\.tabs) == [[ids[0], ids[1]]])
    }

    @Test func aReopenedTabNeverFillsAStartPagePaneBesideAPage() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a")), b = store.open(url("b"))
        store.close(b)
        store.select(a)
        store.split(window, showing: nil)
        let empty = try #require(store.windows[0].panes[1])
        #expect(store.reopenLastClosed() == [b])
        #expect(store.windows[0].panes == [b], "alone, not beside a")
        #expect(store.windows[0].splits.map(\.tabs) == [[a, empty]], "a and its empty half stay an entry")
    }

    @Test func mergingAWindowKeepsItsSplits() {
        let store = makeStore()
        let first = store.windows[0].id
        let a = store.open(url("a"))
        let second = store.addWindow()
        let b = store.open(url("b"), in: second), c = store.open(url("c"), in: second)
        store.select(b)
        store.split(second, showing: c)
        store.mergeWindow(second, into: first)
        #expect(store.windows[0].panes == [a])
        #expect(store.windows[0].splits.map(\.tabs) == [[b, c]])
        store.select(c)
        #expect(store.windows[0].panes == [b, c])
    }

    @Test func archivingAHalfEndsAParkedSplit() async {
        let (store, _, t) = splitStore()
        store.select(t[2])
        clock.advance(2 * 86_400)
        store.select(t[3])
        let archived = await store.archiveIdleTabs(after: .oneDay)
        #expect(Set(archived) == [t[0], t[1]], "c was on screen until now")
        #expect(store.windows[0].splits.isEmpty)
    }

    // MARK: Saved sessions

    @Test func splitsSurviveARoundTripShownOrParked() {
        let (store, window, t) = splitStore()
        store.select(t[2])
        store.split(window, showing: t[3])
        let restored = makeStore(store.session)
        #expect(restored.windows[0].panes == [t[2], t[3]])
        #expect(restored.windows[0].splits == store.windows[0].splits)
        restored.select(t[0])
        #expect(restored.windows[0].panes == [t[0], t[1]])
    }

    @Test func aParkedSplitComesBackParked() {
        let (store, _, t) = splitStore()
        store.select(t[2])
        let restored = makeStore(store.session)
        #expect(restored.windows[0].panes == [t[2]])
        #expect(restored.windows[0].splits.map(\.tabs) == [[t[0], t[1]]])
    }

    @Test func damagedSplitsAreDropped() {
        let window = WindowID()
        let entries = ["a", "b", "c", "d"].map { TabEntry(url: url($0), createdAt: clock.now) }
        let ids = entries.map(\.id)
        let good = TabSplit(tabs: [ids[2], ids[3]], focused: 9)
        let session = TabSession(
            windows: [WindowSession(id: window, tabIDs: ids, panes: [ids[0]], focusedPane: 0, splits: [
                TabSplit(tabs: [ids[1]]),
                TabSplit(tabs: [ids[1], ids[1]]),
                TabSplit(tabs: [ids[1], TabID()]),
                TabSplit(tabs: [ids[1], ids[2], ids[3]]),
                good,
                TabSplit(id: good.id, tabs: [ids[0], ids[1]]),
                TabSplit(tabs: [ids[3], ids[1]]),
            ])],
            tabs: entries
        )
        let store = makeStore(session)
        #expect(store.windows[0].splits.map(\.id) == [good.id])
        #expect(store.windows[0].splits[0].focused == 1, "a focus out of range is clamped")
        #expect(store.windows[0].panes == [ids[0]])
    }

    @Test func aSavedSplitWithATabOnScreenShowsWhole() {
        let window = WindowID()
        let entries = ["a", "b"].map { TabEntry(url: url($0), createdAt: clock.now) }
        let ids = entries.map(\.id)
        let session = TabSession(
            windows: [WindowSession(id: window, tabIDs: ids, panes: [ids[1]], focusedPane: 0, splits: [TabSplit(tabs: ids)])],
            tabs: entries
        )
        let store = makeStore(session)
        #expect(store.windows[0].panes == ids)
        #expect(store.windows[0].focusedPane == 1)
    }

    @Test func settlingAgainChangesNothing() {
        let (store, window, t) = splitStore()
        store.select(t[2])
        store.split(window, showing: t[3])
        let before = store.windows[0]
        store.focusPane(1, in: window)
        store.select(t[3])
        #expect(store.windows[0] == before)
    }

    // MARK: Pair (a tab dragged onto another's row; the undo of Separate Tabs)

    @Test func pairingShowsTheSplitWithTheTargetWhereItWas() {
        let store = makeStore()
        let window = store.windows[0].id
        let t = ["a", "b", "c", "d"].map { store.open(url($0)) }
        store.select(t[3])
        // a dragged onto c: c keeps its place on the left, a joins it on the right, focused.
        #expect(store.pair(t[2], t[0], focused: 1, in: window, show: true))
        #expect(store.windows[0].panes == [t[2], t[0]])
        #expect(store.windows[0].focusedPane == 1)
        #expect(store.windows[0].shownSplit?.tabs == [t[2], t[0]])
        #expect(store.windows[0].tabIDs == [t[1], t[2], t[0], t[3]], "the pair stands where c was")
        #expect(store.selectedTabID(in: window) == t[0])
    }

    @Test func pairingOffScreenKeepsThePageOnScreen() {
        let store = makeStore()
        let window = store.windows[0].id
        let t = ["a", "b", "c"].map { store.open(url($0)) }
        store.select(t[2])
        #expect(store.pair(t[0], t[1], focused: 0, in: window, show: false))
        #expect(store.windows[0].panes == [t[2]])
        #expect(store.windows[0].splits.map(\.tabs) == [[t[0], t[1]]])
        #expect(store.windows[0].shownSplit == nil)
    }

    @Test func pairingRefusesASplitAnotherModeAndAnotherProfile() throws {
        let (store, window, t) = splitStore()
        let before = store.windows[0]
        #expect(!store.pair(t[2], t[0], focused: 1, in: window, show: true), "a is a half of a split already")
        #expect(!store.pair(t[1], t[3], focused: 1, in: window, show: true), "so is b")
        #expect(!store.pair(t[2], t[2], focused: 1, in: window, show: true), "one tab")
        let p = store.open(url("p"), inBackground: true, isPrivate: true)
        #expect(!store.pair(t[2], p, focused: 1, in: window, show: true), "another mode")
        let work = try #require(store.addProfile(named: "Work"))
        let w = store.open(url("w"), inBackground: true, profile: work)
        #expect(!store.pair(t[2], w, focused: 1, in: window, show: true), "D9: another profile")
        #expect(store.windows[0].panes == before.panes)
        #expect(store.windows[0].splits == before.splits)
    }

    @Test func separatedTabsPairAgainAsTheyWere() {
        let (store, window, t) = splitStore()
        let split = store.windows[0].splits[0]
        store.separate(split.id, in: window)
        #expect(store.windows[0].splits.isEmpty)
        #expect(store.pair(t[0], t[1], focused: split.focused, in: window, show: false))
        #expect(store.windows[0].splits.map(\.tabs) == [[t[0], t[1]]])
        #expect(store.windows[0].splits[0].focused == 1)
    }
}
