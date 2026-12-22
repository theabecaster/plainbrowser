@testable import BrowserCore
import Foundation
import Testing

/// Splits as list entries (docs/research/tab-model-2026-11-30.md, section 4, lane 7): a list reads
/// as entries, a split's empty pane is an empty tab, a split pairs one profile (D9), and sessions
/// saved before come back with their split whole.
@MainActor
@Suite struct SplitEntryModelTests {
    let clock = TestClock()

    func makeStore(_ session: TabSession = .empty) -> TabStore {
        let clock = clock
        return TabStore(session: session, persistence: RecordingPersistence(), now: { clock.now })
    }

    func url(_ name: String) -> URL { URL(string: "https://\(name).example/")! }

    // MARK: Entries

    @Test func aListReadsAsEntriesWithEachSplitOnceAtItsLeftHalf() {
        let store = makeStore()
        let window = store.windows[0].id
        let t = ["a", "b", "c", "d", "e"].map { store.open(url($0)) }
        store.select(t[1])
        store.split(window, showing: t[3])
        let split = store.windows[0].splits[0]
        #expect(split.tabs == [t[1], t[3]])
        let entries = store.entries(in: window)
        #expect(entries.map(\.id) == [t[0], split.id, t[2], t[4]], "halves sit together, the split at its left half")
        #expect(entries[1] == .split(split))
        #expect(entries[1].focusedTabID == t[3])
        #expect(entries[1].tabIDs == [t[1], t[3]])
        // Parked, it is the same entry.
        store.select(t[4])
        #expect(store.entries(in: window).map(\.id) == [t[0], split.id, t[2], t[4]])
        #expect(store.entry(of: t[3]) == .split(store.windows[0].splits[0]))
        #expect(store.entry(of: t[4]) == .tab(t[4]))
    }

    @Test func aPrivateSplitIsAnEntryOfThePrivateListOnly() {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a"))
        let p = store.open(url("p"), isPrivate: true)
        let q = store.open(url("q"), inBackground: true, isPrivate: true)
        store.split(window, showing: q)
        let split = store.windows[0].splits[0]
        #expect(store.entries(in: window, private: true) == [.split(split)])
        #expect(store.entries(in: window) == [.tab(a)])
        #expect(split.tabs.contains(p))
    }

    @Test func entriesOfAnotherProfileListNeverShowThisProfilesSplit() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let work = try #require(store.addProfile(named: "Work"))
        let a = store.open(url("a")), b = store.open(url("b"))
        store.select(a)
        store.split(window, showing: b)
        let w = store.open(url("w"), profile: work)
        #expect(store.entries(in: window, profile: work) == [.tab(w)])
        #expect(store.entries(in: window, profile: Profile.defaultID).map(\.isSplit) == [true])
    }

    /// W6 (bug audit): a link opened in the background from a split's left page goes after the
    /// whole split, so the split stays one entry (one switcher card with its close and menu).
    @Test func aChildOfASplitsLeftHalfGoesAfterTheSplit() {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a")), b = store.open(url("b")), z = store.open(url("z"))
        store.select(a)
        store.split(window, showing: b)
        let split = store.windows[0].splits[0]
        #expect(split.tabs == [a, b])
        let c = store.open(url("c"), opener: a, inBackground: true)
        let d = store.open(url("d"), opener: a, inBackground: true)
        let e = store.open(url("e"), opener: b, inBackground: true)
        // The right half's child goes right after it, as any child; the left half's after the pair.
        #expect(store.windows[0].tabIDs == [a, b, e, c, d, z])
        #expect(store.entries(in: window).map(\.id) == [split.id, e, c, d, z])
    }

    // MARK: Empty halves

    @Test func openInOtherPaneOfTheOnlyTabLeavesAnEmptyHalfNotANilPane() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a"))
        store.split(window, showing: a)
        let empty = try #require(store.windows[0].panes[0])
        #expect(store.windows[0].panes == [empty, a])
        #expect(store.tabs[empty]?.url == nil)
        #expect(store.emptyHalfTabIDs == [empty])
        #expect(store.entries(in: window).count == 1, "page and empty half are one entry")
        #expect(store.windows[0].tabIDs == [empty, a])
    }

    @Test func splittingFromAPrivatePageGivesAPrivateEmptyHalf() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let p = store.open(url("p"), isPrivate: true)
        store.split(window, showing: nil)
        let empty = try #require(store.windows[0].panes[1])
        #expect(store.tabs[empty]?.isPrivate == true, "an empty pane beside a private page is private")
        #expect(store.windows[0].privateTabIDs == [p, empty])
        #expect(store.session.tabs.isEmpty, "nothing private is written")
    }

    @Test func aTabChosenIntoTheEmptyHalfTakesItsPlace() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a")), b = store.open(url("b"))
        store.select(a)
        store.split(window, showing: nil)
        let empty = try #require(store.windows[0].panes[1])
        store.select(b)
        #expect(store.windows[0].panes == [a, b])
        #expect(store.windows[0].focusedPane == 1)
        #expect(store.tabs[empty] == nil, "the untouched empty half goes with no trace")
        #expect(store.recentlyClosed.isEmpty)
        #expect(store.windows[0].splits.map(\.tabs) == [[a, b]])
    }

    @Test func anEmptyHalfWithAPageIsTheUsersTab() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a")), b = store.open(url("b"))
        store.select(a)
        store.split(window, showing: nil)
        let half = try #require(store.windows[0].panes[1])
        store.updatePage(half, url: url("typed"), title: "Typed")
        #expect(store.emptyHalfTabIDs.isEmpty)
        store.select(b)
        #expect(store.windows[0].panes == [b], "a page in the half is never replaced")
        #expect(store.windows[0].splits.map(\.tabs) == [[a, half]])
    }

    /// F17: an empty pane never closes its partner. A tab of the other mode shows alone, and the
    /// split stays an entry of its own mode, both halves open.
    @Test func aTabOfTheOtherModeNeverClosesTheEmptyHalfsPartner() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a"))
        store.split(window, showing: nil)
        let empty = try #require(store.windows[0].panes[1])
        let p = store.open(isPrivate: true)
        #expect(store.windows[0].panes == [p])
        #expect(store.tabs[a] != nil && store.tabs[empty] != nil)
        let split = try #require(store.windows[0].splits.first)
        #expect(split.tabs == [a, empty])
        #expect(split.focused == 1, "it comes back on the half the user was on")
        // Coming back to it brings the split whole.
        store.select(a)
        #expect(store.windows[0].panes == [a, empty])
    }

    // MARK: D9

    @Test func aTabOfAnotherProfileNeverTakesTheEmptyHalf() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let work = try #require(store.addProfile(named: "Work"))
        let a = store.open(url("a"))
        let w = store.open(url("w"), inBackground: true, profile: work)
        store.split(window, showing: nil)
        let empty = try #require(store.windows[0].panes[1])
        store.select(w)
        #expect(store.windows[0].panes == [a, empty], "not picked: the window keeps its profile (F14)")
        store.select(w, pickingProfile: true)
        #expect(store.windows[0].panes == [w], "picked in the switcher: shows alone")
        #expect(store.windows[0].splits.map(\.tabs) == [[a, empty]])
    }

    // MARK: Migration and persistence

    /// A session saved before (an empty pane was nil) comes back with the split whole: the empty
    /// pane is an empty tab, so the split the owner had open survives the update.
    @Test func aSavedSplitWithAnEmptyPaneComesBackWhole() throws {
        let window = WindowID()
        let entries = ["a", "b"].map { TabEntry(url: url($0), createdAt: clock.now) }
        let ids = entries.map(\.id)
        let session = TabSession(
            windows: [WindowSession(id: window, tabIDs: ids, panes: [ids[0], nil], focusedPane: 1)],
            tabs: entries
        )
        let store = makeStore(session)
        let empty = try #require(store.windows[0].panes[1])
        #expect(store.windows[0].panes == [ids[0], empty])
        #expect(store.windows[0].focusedPane == 1)
        #expect(store.windows[0].tabIDs == [ids[0], empty, ids[1]])
        #expect(store.entries(in: window).map(\.tabIDs) == [[ids[0], empty], [ids[1]]])
        #expect(store.emptyHalfTabIDs == [empty], "it fills like the empty pane it replaced")
        // Written back, it is an ordinary split now.
        let again = makeStore(store.session)
        #expect(again.windows[0].panes == [ids[0], empty])
        #expect(again.windows[0].splits == store.windows[0].splits)
        #expect(again.emptyHalfTabIDs == [empty])
    }

    @Test func aSavedSplitKeepsItsIDAndFocusAsAnEntry() {
        let window = WindowID()
        let entries = ["a", "b", "c"].map { TabEntry(url: url($0), createdAt: clock.now) }
        let ids = entries.map(\.id)
        let split = TabSplit(tabs: [ids[1], ids[2]], focused: 1)
        let session = TabSession(
            windows: [WindowSession(id: window, tabIDs: ids, panes: [ids[0]], focusedPane: 0, splits: [split])],
            tabs: entries
        )
        let store = makeStore(session)
        #expect(store.entries(in: window) == [.tab(ids[0]), .split(split)])
        store.select(ids[1])
        #expect(store.windows[0].panes == [ids[1], ids[2]])
        #expect(store.windows[0].focusedPane == 0, "the tapped half")
    }

    /// D9: a split of two profiles saved before separates on load; the focused tab stays on screen.
    @Test func aSavedSplitOfTwoProfilesSeparates() {
        let window = WindowID()
        let work = Profile(name: "Work")
        let a = TabEntry(url: url("a"), createdAt: clock.now)
        let w = TabEntry(url: url("w"), profileID: work.id, createdAt: clock.now)
        let session = TabSession(
            windows: [WindowSession(
                id: window, tabIDs: [a.id, w.id], panes: [a.id, w.id], focusedPane: 1, profileID: work.id,
                splits: [TabSplit(tabs: [a.id, w.id], focused: 1)]
            )],
            tabs: [a, w], profiles: [.personal, work]
        )
        let store = makeStore(session)
        #expect(store.windows[0].splits.isEmpty)
        #expect(store.windows[0].panes == [w.id])
        #expect(store.tabs[a.id] != nil, "both tabs stay open")
    }
}
