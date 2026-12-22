@testable import BrowserCore
import Foundation
import Synchronization
import Testing

@MainActor
@Suite struct TabStoreTests {
    let clock = TestClock()
    let persistence = RecordingPersistence()

    func makeStore(_ session: TabSession = .empty) -> TabStore {
        let clock = clock
        return TabStore(session: session, persistence: persistence, now: { clock.now })
    }

    func url(_ name: String) -> URL { URL(string: "https://\(name).example/")! }

    // MARK: Open and select

    @Test func openAppendsAndSelectsUnlessInBackground() {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a"))
        let b = store.open(url("b"))
        let c = store.open(url("c"), inBackground: true)
        #expect(store.windows[0].tabIDs == [a, b, c])
        #expect(store.selectedTabID(in: window) == b)
        store.select(c)
        #expect(store.selectedTabID(in: window) == c)
        #expect(persistence.lastSession?.windows[0].panes == [c])
    }

    @Test func aTabTheEngineMadeKeepsItsID() {
        let store = makeStore()
        let opener = store.open(url("a"))
        let popup = UUID()
        #expect(store.open(url("b"), opener: opener, id: popup) == popup)
        #expect(store.tabs[popup]?.openerID == opener)
        #expect(store.windows[0].tabIDs == [opener, popup])
    }

    @Test func selectingStampsBothTabsAsSeen() {
        let store = makeStore()
        let a = store.open(url("a"))
        clock.advance(100)
        let b = store.open(url("b"))
        #expect(store.tabs[a]?.lastActiveAt == clock.now, "the tab leaving the screen was seen until now")
        clock.advance(100)
        store.select(a)
        #expect(store.tabs[a]?.lastActiveAt == clock.now)
        #expect(store.tabs[b]?.lastActiveAt == clock.now)
    }

    @Test func childTabsOpenAfterOpenerAndItsEarlierChildren() {
        let store = makeStore()
        let a = store.open(url("a"))
        let z = store.open(url("z"), inBackground: true)
        let child1 = store.open(url("c1"), opener: a, inBackground: true)
        let child2 = store.open(url("c2"), opener: a, inBackground: true)
        #expect(store.windows[0].tabIDs == [a, child1, child2, z])
        #expect(store.tabs[child2]?.openerID == a)
    }

    @Test func privateOpenerMakesAPrivateChild() {
        let store = makeStore()
        let p = store.open(url("p"), isPrivate: true)
        let child = store.open(url("c"), opener: p)
        #expect(store.tabs[child]?.isPrivate == true)
        #expect(store.windows[0].privateTabIDs == [p, child])
        #expect(store.windows[0].tabIDs.isEmpty)
    }

    // MARK: Close

    @Test func closingAChildReturnsToItsOpener() {
        let store = makeStore()
        let a = store.open(url("a"))
        _ = store.open(url("b"), inBackground: true)
        let child = store.open(url("c"), opener: a)
        store.close(child)
        #expect(store.selectedTabID(in: store.windows[0].id) == a)
    }

    @Test func closingSelectsNextThenPreviousThenStartPage() {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a")), b = store.open(url("b")), c = store.open(url("c"))
        store.select(b)
        store.close(b)
        #expect(store.selectedTabID(in: window) == c)
        store.close(c)
        #expect(store.selectedTabID(in: window) == a)
        store.close(a)
        #expect(store.selectedTabID(in: window) == nil)
        #expect(store.tabs.isEmpty)
    }

    @Test func closedChildrenLoseTheirOpener() {
        let store = makeStore()
        let a = store.open(url("a"))
        let child = store.open(url("c"), opener: a, inBackground: true)
        store.close(a)
        #expect(store.tabs[child]?.openerID == nil)
    }

    // MARK: Recently closed

    @Test func discardLeavesNothingToReopen() {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a"))
        let empty = store.open()
        store.select(a)
        store.discard(empty)
        #expect(store.windows[0].tabIDs == [a])
        #expect(store.recentlyClosed.isEmpty)
        #expect(store.selectedTabID(in: window) == a)
        #expect(persistence.lastSession?.tabs.map(\.id) == [a])
        // Left on the start page: nothing takes the pane.
        let other = store.open()
        store.discard(other, refillingPane: false)
        #expect(store.selectedTabID(in: window) == nil)
        #expect(store.windows[0].tabIDs == [a])
    }

    /// An empty tab is a tab (docs/state-rules.md, principle 7): it closes like any, but has
    /// nothing to reopen, so a close of empty tabs alone makes no batch, and one with pages
    /// brings back the pages only.
    @Test func closingAnEmptyTabMakesNoBatch() {
        let store = makeStore()
        let a = store.open(url("a"))
        let empty = store.open()
        store.close(empty)
        #expect(store.tabs[empty] == nil)
        #expect(store.recentlyClosed.isEmpty, "nothing to reopen")
        let second = store.open()
        store.close([a, second])
        #expect(store.recentlyClosed.count == 1)
        #expect(store.recentlyClosed.last?.tabs.map(\.entry.id) == [a])
    }

    @Test func closeAllOfEmptyTabsAloneMakesNoBatch() {
        let store = makeStore()
        let window = store.windows[0].id
        store.open()
        store.open()
        store.closeAllTabs(in: window)
        #expect(store.windows[0].tabIDs.isEmpty)
        #expect(store.recentlyClosed.isEmpty)
    }

    /// A split of a page and an empty tab closed whole brings back the page alone, as a tab of its
    /// own: the empty half has nothing to reopen.
    @Test func aClosedSplitWithAnEmptyHalfReopensThePageAlone() {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a"))
        let empty = store.open(inBackground: true)
        store.open(url("c"))
        store.select(a)
        store.split(window, showing: empty)
        #expect(store.windows[0].splits.count == 1, "a page and an empty tab are a split entry")
        store.close([a, empty])
        #expect(store.reopenLastClosed() == [a])
        #expect(store.windows[0].splits.isEmpty)
        #expect(store.windows[0].panes == [a])
    }

    /// Empty tabs persist like any regular tab (relaunch brings them back); private ones never.
    @Test func emptyTabsAreSavedAndRestored() {
        let store = makeStore()
        let a = store.open(url("a"))
        let empty = store.open()
        let privateEmpty = store.open(isPrivate: true)
        let saved = persistence.lastSession
        #expect(Set(saved?.tabs.map(\.id) ?? []) == [a, empty])
        #expect(saved?.tabs.contains { $0.id == privateEmpty } == false)
        let restored = makeStore(saved!)
        #expect(restored.windows[0].tabIDs == [a, empty])
        #expect(restored.tabs[empty]?.url == nil)
    }

    @Test func reopenClosedBringsBackExactlyThatBatch() {
        let store = makeStore()
        let a = store.open(url("a")), b = store.open(url("b")), c = store.open(url("c"))
        store.close(a)
        let first = store.recentlyClosed.last!.id
        store.close(b)
        #expect(store.reopenClosed(first) == [a])
        #expect(store.recentlyClosed.count == 1)
        #expect(store.reopenClosed(first).isEmpty, "a batch comes back once")
        #expect(store.windows[0].tabIDs == [a, c])
    }

    @Test func reopenRestoresPositionAndSelection() {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a")), b = store.open(url("b")), c = store.open(url("c"))
        store.select(b)
        store.close(b)
        #expect(store.windows[0].tabIDs == [a, c])
        #expect(store.reopenLastClosed() == [b])
        #expect(store.windows[0].tabIDs == [a, b, c])
        #expect(store.selectedTabID(in: window) == b)
        #expect(store.recentlyClosed.isEmpty)
    }

    @Test func reopenFallsBackToTheOldIndexWhenThePreviousTabIsGone() async {
        let store = makeStore()
        let a = store.open(url("a")), b = store.open(url("b")), c = store.open(url("c")), d = store.open(url("d"))
        clock.advance(2 * 86_400)
        store.select(a)
        store.close(c)
        #expect(await store.archiveIdleTabs(after: .oneDay) == [b], "c's predecessor leaves")
        #expect(store.reopenLastClosed() == [c])
        #expect(store.windows[0].tabIDs == [a, d, c])
    }

    @Test func reopeningAClosedSplitBringsBothPanesBack() {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a")), b = store.open(url("b"))
        store.open(url("c"))
        store.select(a)
        store.split(window, showing: b)
        store.focusPane(0, in: window)
        store.close([a, b])
        #expect(Set(store.reopenLastClosed()) == [a, b])
        #expect(store.windows[0].panes == [a, b])
        #expect(store.windows[0].focusedPane == 0)
    }

    @Test func aReopenedBatchKeepsOpenersInsideIt() {
        let store = makeStore()
        let a = store.open(url("a"))
        let child = store.open(url("c"), opener: a, inBackground: true)
        store.move(child, to: 0)
        store.close([child, a])
        store.reopenLastClosed()
        #expect(store.windows[0].tabIDs == [child, a])
        #expect(store.tabs[child]?.openerID == a)
    }

    @Test func recentlyClosedIsCapped() {
        let store = makeStore()
        for index in 0 ..< FixedChoices.recentlyClosedLimit + 5 {
            store.close(store.open(url("t\(index)")))
        }
        #expect(store.recentlyClosed.count == FixedChoices.recentlyClosedLimit)
        #expect(store.recentlyClosed.last?.tabs.first?.entry.url == url("t\(FixedChoices.recentlyClosedLimit + 4)"))
    }

    @Test func privateTabsNeverEnterRecentlyClosed() {
        let store = makeStore()
        store.close(store.open(url("p"), isPrivate: true))
        #expect(store.recentlyClosed.isEmpty)
    }

    // MARK: Close All Tabs

    @Test func closeAllKeepsPinnedTabsAndReopensAsOneBatch() {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a")), b = store.open(url("b")), c = store.open(url("c"))
        store.setPinned(true, for: c)
        #expect(store.windows[0].tabIDs == [c, a, b])
        store.select(b)
        store.closeAllTabs(in: window)
        #expect(store.windows[0].tabIDs == [c])
        #expect(store.selectedTabID(in: window) == nil, "Close All shows the start page")
        #expect(store.recentlyClosed.count == 1)
        #expect(Set(store.reopenLastClosed()) == [a, b])
        #expect(store.windows[0].tabIDs == [c, a, b])
        #expect(store.selectedTabID(in: window) == b)
    }

    @Test func closeAllPrivateLeavesRegularTabs() {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a"))
        store.open(url("p1"), isPrivate: true)
        store.open(url("p2"), isPrivate: true)
        store.closeAllTabs(in: window, private: true)
        #expect(store.windows[0].privateTabIDs.isEmpty)
        #expect(store.windows[0].tabIDs == [a])
        #expect(store.recentlyClosed.isEmpty)
    }

    // MARK: Order and pins

    @Test func moveKeepsPinnedTabsFirst() {
        let store = makeStore()
        let a = store.open(url("a")), b = store.open(url("b")), c = store.open(url("c"))
        store.setPinned(true, for: a)
        store.move(c, to: 0)
        #expect(store.windows[0].tabIDs == [a, c, b], "an unpinned tab can't pass a pinned one")
        store.move(a, to: 2)
        #expect(store.windows[0].tabIDs == [a, c, b], "a pinned tab can't leave the pinned group")
        store.move(b, to: 1)
        #expect(store.windows[0].tabIDs == [a, b, c])
        store.setPinned(false, for: a)
        #expect(store.windows[0].tabIDs == [a, b, c])
        store.setPinned(true, for: c)
        #expect(store.windows[0].tabIDs == [c, a, b])
    }

    /// The strip, sidebar and gallery leave empty tabs out: a place there is a place among the
    /// tabs shown (TestFlight 2611280102: the strip then showed an order the store didn't keep).
    @Test func moveAmongShownTabsSkipsTheHiddenOnes() {
        let store = makeStore()
        let a = store.open(url("a")), hidden = store.open(), b = store.open(url("b")), c = store.open(url("c"))
        // What the strip shows: the store's order without the hidden tab.
        func order() -> [TabID] { store.windows[0].tabIDs.filter { $0 != hidden } }
        store.move(a, to: 2, among: order())
        #expect(order() == [b, c, a], "last of the shown tabs")
        store.move(a, to: 0, among: order())
        #expect(order() == [a, b, c])
        store.move(c, to: 1, among: order())
        #expect(order() == [a, c, b])
        store.move(a, to: 9, among: order())
        #expect(order() == [c, b, a], "past the end is the end")
        #expect(store.windows[0].tabIDs.count == 4, "the hidden tab stays")
    }

    @Test func moveAmongShownTabsKeepsPinnedFirstAndPrivateApart() {
        let store = makeStore()
        let a = store.open(url("a")), b = store.open(url("b"))
        store.setPinned(true, for: a)
        store.move(b, to: 0, among: [a, b])
        #expect(store.windows[0].tabIDs == [a, b], "an unpinned tab can't pass a pinned one")
        let p = store.open(url("p"), isPrivate: true), hidden = store.open(isPrivate: true)
        let q = store.open(url("q"), isPrivate: true)
        store.move(p, to: 1, among: [p, q])
        #expect(store.windows[0].privateTabIDs.filter { $0 != hidden } == [q, p])
        #expect(store.windows[0].tabIDs == [a, b], "the regular list is untouched")
    }

    // MARK: Panes

    @Test func splitMovesAShownTabAndRefillsTheFirstPane() {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a")), b = store.open(url("b"))
        store.split(window, showing: b)
        #expect(store.windows[0].panes == [a, b])
        #expect(store.windows[0].focusedPane == 1)
        store.split(window, showing: a)
        #expect(store.windows[0].panes.count == 2, "at most two panes")
    }

    @Test func splittingAShownPrivateTabRefillsFromPrivateTabs() {
        let store = makeStore()
        let window = store.windows[0].id
        store.open(url("regular"), inBackground: true)
        let p1 = store.open(url("p1"), isPrivate: true)
        let p2 = store.open(url("p2"), isPrivate: true)
        store.split(window, showing: p2)
        #expect(store.windows[0].panes == [p1, p2])
    }

    @Test func selectingATabInTheOtherPaneSwapsPanes() {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a")), b = store.open(url("b"))
        store.split(window, showing: b)
        store.focusPane(0, in: window)
        #expect(store.selectedTabID(in: window) == a)
        store.select(b, pane: 0)
        #expect(store.windows[0].panes == [b, a])
        store.select(b)
        #expect(store.windows[0].focusedPane == 0)
        store.swapPanes(in: window)
        #expect(store.windows[0].panes == [a, b])
        #expect(store.windows[0].focusedPane == 1)
        store.closePane(0, in: window)
        #expect(store.windows[0].panes == [b])
        #expect(store.tabs[a] != nil, "closing a pane keeps its tab")
    }

    @Test func persistedPanesNeverNamePrivateTabs() {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a"))
        let p = store.open(url("p"), isPrivate: true)
        let q = store.open(url("q"), inBackground: true, isPrivate: true)
        store.split(window, showing: q)
        #expect(store.windows[0].panes == [p, q])
        let session = store.session
        #expect(session.windows[0].panes == [nil, nil])
        #expect(session.windows[0].splits.isEmpty, "a private split is never written")
        #expect(session.tabs.map(\.id) == [a])
    }

    // MARK: Archive

    @Test func archiveMovesOnlyIdleTabsThatAreFreeToGo() async {
        let store = makeStore()
        let window = store.windows[0].id
        let idle = store.open(url("idle"), inBackground: true)
        let pinned = store.open(url("pinned"), inBackground: true)
        store.setPinned(true, for: pinned)
        let busy = store.open(url("media"), inBackground: true)
        let privateTab = store.open(url("private"), inBackground: true, isPrivate: true)
        let shown = store.open(url("shown"))
        clock.advance(ArchiveAfter.oneDay.interval! + 1)
        let fresh = store.open(url("fresh"), inBackground: true)
        store.isTabInUse = { $0 == busy }

        #expect(await store.archiveIdleTabs(after: .never).isEmpty)
        let archived = await store.archiveIdleTabs(after: .oneDay)
        #expect(archived == [idle])
        #expect(store.tabs[idle] == nil)
        #expect(Set(store.windows[0].tabIDs) == [pinned, busy, shown, fresh])
        #expect(store.windows[0].privateTabIDs == [privateTab])
        #expect(store.selectedTabID(in: window) == shown)
        guard case .archive(let entries, let date) = persistence.recorded.first(where: {
            if case .archive = $0 { true } else { false }
        }) else {
            Issue.record("no archive change")
            return
        }
        #expect(entries.map(\.id) == [idle])
        #expect(date == clock.now)
    }

    /// An idle empty tab stays open: archived, it would bring nothing back.
    @Test func archiveLeavesEmptyTabsOpen() async {
        let store = makeStore()
        let empty = store.open(inBackground: true)
        let idle = store.open(url("idle"), inBackground: true)
        store.open(url("shown"))
        clock.advance(ArchiveAfter.oneDay.interval! + 1)
        #expect(await store.archiveIdleTabs(after: .oneDay) == [idle])
        #expect(store.tabs[empty] != nil)
    }

    /// The switcher's "N tabs archived" (D5): each pass adds its tabs to their profile's count,
    /// and taking the count clears it, so the notice shows once per pass.
    @Test func archivePassesCountTabsForTheSwitchersNoticeOnce() async {
        let store = makeStore()
        let work = store.addProfile(named: "Work")!
        let a = store.open(url("a"), inBackground: true)
        let b = store.open(url("b"), inBackground: true)
        let w = store.open(url("w"), inBackground: true, profile: work)
        store.open(url("shown"))
        clock.advance(ArchiveAfter.oneDay.interval! + 1)
        let later = store.open(url("later"), inBackground: true)
        #expect(Set(await store.archiveIdleTabs(after: .oneDay)) == [a, b, w])
        #expect(store.unannouncedArchived == [Profile.defaultID: 2, work: 1])
        // A second pass before the switcher opens adds to the count.
        clock.advance(ArchiveAfter.oneDay.interval! + 1)
        #expect(await store.archiveIdleTabs(after: .oneDay) == [later])
        #expect(store.takeArchiveNotice(for: Profile.defaultID) == 3)
        #expect(store.takeArchiveNotice(for: Profile.defaultID) == 0, "said once")
        #expect(store.unannouncedArchived == [work: 1], "another profile's count waits for its list")
        // A pass that moves nothing says nothing.
        #expect(await store.archiveIdleTabs(after: .oneDay).isEmpty)
        #expect(store.takeArchiveNotice(for: Profile.defaultID) == 0)
    }

    /// The first pass after the default moved to a day: many tabs at once, all counted for the
    /// switcher's "N tabs archived · Show" notice, which says so once.
    @Test func aBigFirstPassIsCountedForTheNotice() async {
        let store = makeStore()
        for n in 0..<40 { store.open(url("old\(n)"), inBackground: true) }
        store.open(url("shown"))
        clock.advance(3 * 86_400)
        #expect(await store.archiveIdleTabs(after: .oneDay).count == 40)
        #expect(store.takeArchiveNotice(for: Profile.defaultID) == 40)
        #expect(store.takeArchiveNotice(for: Profile.defaultID) == 0)
    }

    /// The archive keeps 1,000 tabs and drops its oldest past that: a pass with room for only
    /// some archives the longest idle first and leaves the rest open for a later pass.
    @Test func aPassMovesOnlyWhatFitsTheArchiveOldestFirst() async {
        let store = makeStore()
        let oldest = store.open(url("oldest"), inBackground: true)
        clock.advance(3600)
        let middle = store.open(url("middle"), inBackground: true)
        clock.advance(3600)
        let newest = store.open(url("newest"), inBackground: true)
        store.open(url("shown"))
        clock.advance(3 * 86_400)
        #expect(await store.archiveIdleTabs(after: .oneDay, room: 0).isEmpty)
        #expect(await store.archiveIdleTabs(after: .oneDay, room: 2) == [oldest, middle])
        #expect(store.tabs[newest] != nil, "left open for the next pass")
        #expect(store.takeArchiveNotice(for: Profile.defaultID) == 2)
        #expect(await store.archiveIdleTabs(after: .oneDay, room: 5) == [newest])
    }

    /// A tab that plays media does not use a slot: the next idle one moves instead.
    @Test func aBusyTabDoesNotUseUpTheRoom() async {
        let store = makeStore()
        let busy = store.open(url("busy"), inBackground: true)
        clock.advance(3600)
        let idle = store.open(url("idle"), inBackground: true)
        store.open(url("shown"))
        clock.advance(3 * 86_400)
        store.isTabInUse = { $0 == busy }
        #expect(await store.archiveIdleTabs(after: .oneDay, room: 1) == [idle])
    }

    @Test func archiveIntervalsFollowTheSetting() async {
        let store = makeStore()
        let tab = store.open(url("a"), inBackground: true)
        clock.advance(13 * 3600)
        #expect(await store.archiveIdleTabs(after: .oneDay).isEmpty)
        #expect(await store.archiveIdleTabs(after: .oneWeek).isEmpty)
        #expect(await store.archiveIdleTabs(after: .twelveHours) == [tab])
    }

    @Test func restoringAnArchivedTabOpensAndShowsIt() async {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a"))
        let entry = TabEntry(url: url("old"), title: "Old", createdAt: clock.now.addingTimeInterval(-9_999))
        clock.advance(60)
        let restored = store.restoreArchived(entry)
        #expect(restored == entry.id)
        #expect(store.windows[0].tabIDs == [a, entry.id])
        #expect(store.selectedTabID(in: window) == entry.id)
        #expect(store.tabs[entry.id]?.lastActiveAt == clock.now, "restoring counts as opening")
        #expect(store.tabs[entry.id]?.title == "Old")
    }

    /// W14d of the bug audit: two windows' archive lists read before either restored the tab.
    /// The second restore makes nothing: the tab stays in the first window, whose selection the
    /// second never moves, and one unarchive is written.
    @Test func aTabRestoredTwiceComesBackOnce() throws {
        let store = makeStore()
        let first = store.windows[0].id
        let a = store.open(url("a"), in: first)
        let second = store.addWindow()
        let b = store.open(url("b"), in: second)
        let entry = TabEntry(url: url("old"), title: "Old", createdAt: clock.now)
        let restored = try #require(store.restoreArchived(entry, in: first))
        store.select(a)
        let revision = store.archiveRevision

        #expect(store.restoreArchived(entry, in: second) == restored)
        #expect(store.windows[0].tabIDs == [a, restored])
        #expect(store.windows[1].tabIDs == [b])
        #expect(store.selectedTabID(in: first) == a, "another window's screen is its own to change")
        #expect(store.selectedTabID(in: second) == b)
        #expect(persistence.recorded.filter { $0 == .unarchive([entry.id]) }.count == 1)
        #expect(store.archiveRevision == revision)

        // Asked again from its own window, it shows there.
        #expect(store.restoreArchived(entry, in: first) == restored)
        #expect(store.selectedTabID(in: first) == restored)
    }

    /// A row read before its tab left the archive (deleted, or restored and closed since)
    /// brings nothing back; archived again, the tab restores as before.
    @Test func aTabThatLeftTheArchiveIsNotRestoredFromAStaleRow() throws {
        let store = makeStore()
        let deleted = TabEntry(url: url("gone"), createdAt: clock.now)
        store.deleteArchived([deleted.id])
        #expect(store.restoreArchived(deleted) == nil)
        #expect(store.tabs[deleted.id] == nil)

        let closed = TabEntry(url: url("closed"), createdAt: clock.now)
        let id = try #require(store.restoreArchived(closed))
        store.close(id)
        #expect(store.restoreArchived(closed) == nil)
        #expect(store.tabs[closed.id] == nil)
        #expect(persistence.recorded.filter { $0 == .unarchive([closed.id]) }.count == 1)
    }

    /// Rows a prune or a clear took (by when they were archived) bring nothing back; rows
    /// younger than the cutoff, or archived after the clear, still do.
    @Test func rowsAPruneOrAClearTookAreNotRestored() {
        let store = makeStore()
        let old = TabEntry(url: url("old"), createdAt: clock.now)
        let oldAt = clock.now
        clock.advance(FixedChoices.archivedTabLifetime + 60)
        store.pruneArchive()
        #expect(store.restoreArchived(old, archivedAt: oldAt) == nil)
        #expect(store.tabs[old.id] == nil)
        let fresh = TabEntry(url: url("fresh"), createdAt: clock.now)
        #expect(store.restoreArchived(fresh, archivedAt: clock.now) == fresh.id, "younger than the cutoff")

        let cleared = TabEntry(url: url("cleared"), createdAt: clock.now)
        let clearedAt = clock.now
        clock.advance(1)
        store.clearArchive()
        #expect(store.restoreArchived(cleared, archivedAt: clearedAt) == nil)
        clock.advance(1)
        let later = TabEntry(url: url("later"), createdAt: clock.now)
        #expect(store.restoreArchived(later, archivedAt: clock.now) == later.id, "archived after the clear")
    }

    /// A deleted profile's archive went with it: a stale row of it brings nothing back, in no
    /// other profile, and the archive's change reaches every window.
    @Test func aDeletedProfilesArchivedTabIsNotRestored() throws {
        let store = makeStore()
        let work = try #require(store.addProfile(named: "Work"))
        let entry = TabEntry(url: url("w"), profileID: work, createdAt: clock.now)
        let revision = store.archiveRevision
        store.deleteProfile(work)
        #expect(store.archiveRevision > revision)
        #expect(store.restoreArchived(entry) == nil)
        #expect(store.tabs[entry.id] == nil)
    }

    @Test func aRestoredTabArchivedAgainRestoresAgain() async throws {
        let store = makeStore()
        let a = store.open(url("a"))
        let entry = TabEntry(url: url("old"), createdAt: clock.now)
        let id = try #require(store.restoreArchived(entry, inBackground: true))
        clock.advance(13 * 3600)
        #expect(await store.archiveIdleTabs(after: .twelveHours) == [id])
        #expect(store.tabs[id] == nil)
        #expect(store.selectedTabID(in: store.windows[0].id) == a)
        #expect(store.restoreArchived(entry) == id)
        #expect(store.tabs[id] != nil)
    }

    @Test func deletingArchivedTabsGoesToPersistence() {
        let store = makeStore()
        let id = TabID()
        store.deleteArchived([id])
        store.clearArchive()
        #expect(persistence.recorded == [.deleteArchived([id]), .deleteArchived(nil)])
    }

    @Test func pruningAsksForTabsArchivedOver30DaysAgo() {
        let store = makeStore()
        store.pruneArchive()
        #expect(persistence.recorded == [.pruneArchive(archivedBefore: clock.now.addingTimeInterval(-30 * 86_400))])
    }

    // MARK: Pages, thumbnails, persistence

    @Test func pageAndThumbnailUpdatesArePersistedOnlyWhenChanged() {
        let store = makeStore()
        let a = store.open(url("a"))
        let before = persistence.recorded.count
        store.updatePage(a, url: url("a"), title: nil)
        #expect(persistence.recorded.count == before)
        store.updatePage(a, url: url("a2"), title: "A2")
        store.setThumbnail(TabThumbnail(fileName: "\(a.uuidString).jpg", revision: 1), for: a)
        #expect(persistence.recorded.count == before + 2)
        #expect(persistence.lastSession?.tabs.first?.title == "A2")
        #expect(persistence.lastSession?.tabs.first?.thumbnail?.revision == 1)
    }

    @Test func privateTabChangesNeverReachPersistence() {
        let store = makeStore()
        let p = store.open(url("p"), inBackground: true, isPrivate: true)
        store.updatePage(p, url: url("secret"), title: "Secret")
        store.move(p, to: 0)
        #expect(persistence.recorded.allSatisfy { change in
            guard case .session(let session) = change else { return true }
            return session.tabs.isEmpty
        })
        #expect(persistence.recorded.isEmpty)
    }

    // MARK: Restoring a session

    @Test func initNormalizesAStoredSession() {
        let window = WindowID()
        let a = TabEntry(createdAt: clock.now), b = TabEntry(isPinned: true, createdAt: clock.now)
        let stray = TabEntry(createdAt: clock.now)
        let session = TabSession(
            windows: [WindowSession(id: window, tabIDs: [a.id, b.id, TabID()], panes: [a.id, a.id, b.id], focusedPane: 7)],
            tabs: [a, b, stray]
        )
        let store = makeStore(session)
        #expect(store.windows.count == 1)
        #expect(store.windows[0].tabIDs == [b.id, a.id, stray.id], "pinned first; unknown ids dropped; strays join")
        #expect(store.windows[0].panes == [a.id, nil], "two panes at most, never one tab twice")
        #expect(store.windows[0].focusedPane == 1)
        #expect(persistence.recorded.isEmpty, "loading writes nothing")
    }

    // MARK: Windows

    @Test func closingAWindowIsOneBatchAndReopensIntoAnotherWindow() {
        let store = makeStore()
        let first = store.windows[0].id
        let second = store.addWindow()
        let a = store.open(url("a"), in: second)
        let b = store.open(url("b"), in: second)
        store.open(url("p"), in: second, isPrivate: true)
        store.closeWindow(second)
        #expect(store.windows.map(\.id) == [first])
        #expect(store.tabs.isEmpty)
        #expect(store.reopenLastClosed() == [a, b])
        #expect(store.windows[0].tabIDs == [a, b])
        #expect(store.windowID(of: a) == first)
    }

    @Test func reopenPrefersTheWindowsOwnCloseAndUsesItForAGoneWindow() {
        let store = makeStore()
        let first = store.windows[0].id
        let second = store.addWindow()
        let a = store.open(url("a"), in: first)
        let b = store.open(url("b"), in: second)
        store.close(a)
        store.close(b)
        // The first window's own close, though b's is newer.
        #expect(store.reopenLastClosed(window: first) == [a])
        #expect(store.windowID(of: a) == first)
        let third = store.addWindow()
        let c = store.open(url("c"), in: third)
        store.closeWindow(third)
        // c's window is gone: it comes back in the window that asked.
        #expect(store.reopenLastClosed(window: first) == [c], "the first window closed nothing left: the newest batch")
        #expect(store.windowID(of: c) == first)
    }

    @Test func addWindowKeepsAnExistingIDAndMergeMovesEveryTab() {
        let store = makeStore()
        let first = store.windows[0].id
        let second = WindowID()
        #expect(store.addWindow(id: second) == second)
        #expect(store.addWindow(id: second) == second)
        #expect(store.windows.count == 2)
        let a = store.open(url("a"), in: first)
        let b = store.open(url("b"), in: second)
        let p = store.open(url("p"), in: second, isPrivate: true)
        store.setPinned(true, for: b)
        store.mergeWindow(second, into: first)
        #expect(store.windows.map(\.id) == [first])
        #expect(store.windows[0].tabIDs == [b, a], "a pinned tab stays first")
        #expect(store.windows[0].privateTabIDs == [p])
        #expect(store.windowID(of: b) == first)
        #expect(store.windows[0].panes == [a], "the target's panes stay")
        store.mergeWindow(first, into: first)
        #expect(store.windows.count == 1)
    }

    @Test func aClosedSplitWindowReopensSplit() {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a")), b = store.open(url("b"))
        store.split(window, showing: b)
        store.closeWindow(window)
        #expect(store.windows[0].panes == [nil])
        store.reopenLastClosed()
        #expect(store.windows[0].panes == [a, b])
        #expect(store.windows[0].focusedPane == 1)
    }

    @Test func restoringFromTheArchiveTellsPersistence() {
        let store = makeStore()
        let entry = TabEntry(createdAt: clock.now)
        store.restoreArchived(entry, inBackground: true)
        #expect(persistence.recorded.contains(.unarchive([entry.id])))
    }

    @Test func theLastWindowIsEmptiedNotRemoved() {
        let store = makeStore()
        let window = store.windows[0].id
        store.open(url("a"))
        store.closeWindow(window)
        #expect(store.windows.map(\.id) == [window])
        #expect(store.windows[0].tabIDs.isEmpty)
    }

    // MARK: Batch close equivalence

    private func makeSeededPair(
        windows: [WindowSession], tabs: [TabEntry] = [], profiles: [Profile] = []
    ) -> (TabStore, TabStore) {
        let session = TabSession(windows: windows, tabs: tabs, profiles: profiles)
        return (makeStore(session), makeStore(session))
    }

    /// Closing a batch through `close(_ ids:)` matches sequential single-tab closes across opener
    /// chains, parked splits promoted mid-batch (including right-side focus and unseated splits),
    /// two-pane collapse, start-page pane orientations, interleaved profiles, private and empty
    /// tabs, duplicate IDs, fallback/empty-half sets, and multiple windows.
    @Test func batchCloseMatchesSequentialCloseAcrossComplexTopologies() throws {
        // 1. Opener chain inside the batch: C -> B -> E; closing [C, B] lands on E, not D.
        do {
            let w = WindowID()
            let (batchStore, seqStore) = makeSeededPair(windows: [
                WindowSession(id: w, tabIDs: [], panes: [nil], focusedPane: 0),
            ])
            let ids = (0..<5).map { _ in TabID() }
            for store in [batchStore, seqStore] {
                _ = store.open(url("a"), in: w, inBackground: true, id: ids[0])
                _ = store.open(url("e"), in: w, inBackground: true, id: ids[4])
                _ = store.open(url("b"), in: w, opener: ids[4], inBackground: true, id: ids[1])
                _ = store.open(url("c"), in: w, opener: ids[1], inBackground: false, id: ids[2])
                _ = store.open(url("d"), in: w, inBackground: true, id: ids[3])
            }
            batchStore.close([ids[2], ids[1], ids[2]])
            seqStore.close(ids[2])
            seqStore.close(ids[1])
            #expect(batchStore.windows == seqStore.windows)
            #expect(batchStore.selectedTabID(in: w) == ids[4])
            #expect(batchStore.tabs == seqStore.tabs)
            #expect(batchStore.recentlyClosed.last?.tabs.count == 2)
        }

        // 2. Active split closed whole + parked split promoted mid-batch with surviving right-side focus.
        do {
            let w = WindowID()
            let ids = (0..<7).map { _ in TabID() }
            let split1ID = UUID()
            let split2ID = UUID()
            let entries = ids.enumerated().map { idx, id in
                TabEntry(id: id, url: url("t\(idx)"), title: "T\(idx)", createdAt: clock.now)
            }
            // [t0, t1 (split1 active), t2, t3, t4 (split2 parked), t5, t6]
            let (batchStore, seqStore) = makeSeededPair(
                windows: [
                    WindowSession(
                        id: w,
                        tabIDs: ids,
                        panes: [ids[0], ids[1]],
                        focusedPane: 1,
                        splits: [
                            TabSplit(id: split1ID, tabs: [ids[0], ids[1]], focused: 1),
                            TabSplit(id: split2ID, tabs: [ids[3], ids[4]], focused: 0),
                        ]
                    ),
                ],
                tabs: entries
            )
            // Close active split (t0, t1), then t2, then t5, landing on split2 (t3, t4) via t3;
            // also check a second store where landing hits right half t4 directly via opener.
            batchStore.close([ids[0], ids[1], ids[2], ids[5]])
            for id in [ids[0], ids[1], ids[2], ids[5]] { seqStore.close(id) }
            #expect(batchStore.windows == seqStore.windows)
            #expect(batchStore.tabs == seqStore.tabs)
            #expect(batchStore.windows[0].panes == [ids[3], ids[4]])
            #expect(batchStore.windows[0].splits.first?.id == split2ID)
            #expect(batchStore.windows[0].splits.first?.focused == 0)

            let closed = try #require(batchStore.recentlyClosed.last?.tabs)
            #expect(closed.map(\.entry.id) == [ids[0], ids[1], ids[2], ids[5]])
            #expect(closed[0].previousTabID == nil)
            #expect(closed[1].previousTabID == ids[0])
            #expect(closed[2].previousTabID == ids[1])
            #expect(closed[3].previousTabID == ids[4])
            #expect(closed[0].splitID == split1ID && closed[1].splitID == split1ID)
            #expect(closed[0].splitSide == 0 && closed[1].splitSide == 1)
            #expect(closed[0].splitFocused == false && closed[1].splitFocused == true)
            #expect(closed[0].pane == 0 && closed[1].pane == 1)
            #expect(closed[0].wasFocused == false && closed[1].wasFocused == true)
            #expect(closed[2].splitID == nil && closed[3].splitID == nil)

            // Reopening the batch brings back split1 intact.
            batchStore.reopenLastClosed()
            #expect(batchStore.windows[0].splits.contains { $0.tabs == [ids[0], ids[1]] })
        }

        // 3. Surviving promoted split landed on its right half keeps split ID and focused == 1.
        do {
            let w = WindowID()
            let ids = (0..<4).map { _ in TabID() }
            let splitID = UUID()
            let entries = [
                TabEntry(id: ids[0], url: url("l"), createdAt: clock.now),
                TabEntry(id: ids[1], url: url("r"), createdAt: clock.now),
                TabEntry(id: ids[2], url: url("child"), openerID: ids[1], createdAt: clock.now),
                TabEntry(id: ids[3], url: url("other"), createdAt: clock.now),
            ]
            let (batchStore, seqStore) = makeSeededPair(
                windows: [
                    WindowSession(
                        id: w, tabIDs: ids, panes: [ids[2]], focusedPane: 0,
                        splits: [TabSplit(id: splitID, tabs: [ids[0], ids[1]], focused: 0)]
                    ),
                ],
                tabs: entries
            )
            batchStore.close([ids[2], ids[3]])
            seqStore.close(ids[2])
            seqStore.close(ids[3])
            #expect(batchStore.windows == seqStore.windows)
            #expect(batchStore.windows[0].panes == [ids[0], ids[1]])
            #expect(batchStore.windows[0].focusedPane == 1)
            #expect(batchStore.windows[0].splits.first?.id == splitID)
            #expect(batchStore.windows[0].splits.first?.focused == 1)
        }

        // 4. Unseated parked split [A, C, B] (from background child open): close a prior tab first
        // so `flushBatchWindow` performs a real mid-batch flush before promoting (A, B) -> [A, B, C, D],
        // and interleave a second window to verify fallback stays isolated per window.
        do {
            let w1 = WindowID(), w2 = WindowID()
            let ids = (0..<6).map { _ in TabID() } // x, a, c, b, d, e
            let w2IDs = (0..<3).map { _ in TabID() }
            let splitID = UUID()
            let entries = ids.enumerated().map { idx, id in
                TabEntry(id: id, url: url("u\(idx)"), createdAt: clock.now)
            } + w2IDs.enumerated().map { idx, id in
                TabEntry(id: id, url: url("other\(idx)"), createdAt: clock.now)
            }
            let (batchStore, seqStore) = makeSeededPair(
                windows: [
                    WindowSession(
                        id: w1, tabIDs: ids, panes: [ids[0]], focusedPane: 0,
                        splits: [TabSplit(id: splitID, tabs: [ids[1], ids[3]], focused: 0)]
                    ),
                    WindowSession(id: w2, tabIDs: w2IDs, panes: [w2IDs[0]], focusedPane: 0),
                ],
                tabs: entries
            )
            // Closing e first puts e in `state.closed`; then closing x promotes unseated (a, b)
            // (flushing e first and reseating to [a, b, c, d]); closing a collapses to [b]; closing b
            // must pick c (NOT d!), while w2 stays on the batch path and lands on w2IDs[2].
            let order = [ids[5], w2IDs[0], ids[0], w2IDs[1], ids[1], ids[3]]
            batchStore.close(order)
            for id in order { seqStore.close(id) }
            #expect(batchStore.windows == seqStore.windows)
            #expect(batchStore.selectedTabID(in: w1) == ids[2])
            #expect(batchStore.selectedTabID(in: w2) == w2IDs[2])
            #expect(batchStore.tabs == seqStore.tabs)
        }

        // 5. Interleaved profiles, active private tab with regular opener, cross-window opener,
        // fallbackTabIDs removal, and multiple windows.
        do {
            let first = WindowID()
            let second = WindowID()
            let work = ProfileID()
            let (batchStore, seqStore) = makeSeededPair(
                windows: [
                    WindowSession(id: first, tabIDs: [], panes: [nil], focusedPane: 0),
                    WindowSession(id: second, tabIDs: [], panes: [nil], focusedPane: 0),
                ],
                profiles: [.personal, Profile(id: work, name: "Work")]
            )
            let pIDs = (0..<4).map { _ in TabID() }
            let wIDs = (0..<3).map { _ in TabID() }
            let privIDs = (0..<3).map { _ in TabID() }
            let w2IDs = (0..<3).map { _ in TabID() }
            let emptyID = TabID()
            for store in [batchStore, seqStore] {
                _ = store.open(url("p0"), in: first, id: pIDs[0])
                _ = store.open(url("w0"), in: first, inBackground: true, profile: work, id: wIDs[0])
                _ = store.open(url("p1"), in: first, inBackground: true, id: pIDs[1])
                _ = store.open(url("w1"), in: first, inBackground: true, profile: work, id: wIDs[1])
                _ = store.open(url("p2"), in: first, inBackground: true, id: pIDs[2])
                _ = store.open(url("w2"), in: first, inBackground: true, profile: work, id: wIDs[2])
                _ = store.open(url("p3"), in: first, inBackground: true, id: pIDs[3])
                _ = store.open(nil, in: first, inBackground: true, id: emptyID)
                _ = store.open(url("priv0"), in: first, inBackground: true, isPrivate: true, id: privIDs[0])
                _ = store.open(url("priv1"), in: first, opener: pIDs[3], inBackground: true, isPrivate: true, id: privIDs[1])
                _ = store.open(url("priv2"), in: first, inBackground: true, isPrivate: true, id: privIDs[2])
                _ = store.open(url("win2a"), in: second, id: w2IDs[0])
                _ = store.open(url("win2b"), in: second, opener: pIDs[3], inBackground: true, id: w2IDs[1])
                _ = store.open(url("win2c"), in: second, inBackground: true, id: w2IDs[2])
                store.select(pIDs[0])
                // Mark fallback after `select` so it stays set right up to `close`.
                store.markFallback(emptyID)
            }
            #expect(batchStore.fallbackTabIDs.contains(emptyID))
            let toClose = [pIDs[0], w2IDs[0], privIDs[1], wIDs[1], emptyID, pIDs[1], w2IDs[1], pIDs[0]]
            batchStore.close(toClose)
            for id in [pIDs[0], w2IDs[0], privIDs[1], wIDs[1], emptyID, pIDs[1], w2IDs[1]] {
                seqStore.close(id)
            }
            #expect(batchStore.windows == seqStore.windows)
            #expect(batchStore.tabs == seqStore.tabs)
            #expect(batchStore.fallbackTabIDs == seqStore.fallbackTabIDs)
            #expect(!batchStore.fallbackTabIDs.contains(emptyID))
            #expect(batchStore.selectedTabID(in: first) == pIDs[2])
            #expect(batchStore.selectedTabID(in: second) == w2IDs[2])
            // Regular non-empty closed tabs appear in (window, index) order.
            let recorded = batchStore.recentlyClosed.last?.tabs.map(\.entry.id) ?? []
            #expect(recorded == [pIDs[0], pIDs[1], wIDs[1], w2IDs[0], w2IDs[1]])

            // Also exercise closing an active private tab whose opener is a regular tab.
            let pw = WindowID()
            let reg = TabID(), pr0 = TabID(), pr1 = TabID(), pr2 = TabID()
            let (pBatch, pSeq) = makeSeededPair(windows: [
                WindowSession(id: pw, tabIDs: [], panes: [nil], focusedPane: 0),
            ])
            for store in [pBatch, pSeq] {
                _ = store.open(url("reg"), in: pw, id: reg)
                _ = store.open(url("pr0"), in: pw, inBackground: true, isPrivate: true, id: pr0)
                _ = store.open(url("pr1"), in: pw, opener: reg, inBackground: false, isPrivate: true, id: pr1)
                _ = store.open(url("pr2"), in: pw, inBackground: true, isPrivate: true, id: pr2)
            }
            pBatch.close([pr1, pr0])
            pSeq.close(pr1)
            pSeq.close(pr0)
            #expect(pBatch.windows == pSeq.windows)
            #expect(pBatch.selectedTabID(in: pw) == pr2)
        }

        // 6. Both empty-half split orientations [empty, X] and [X, empty] clear `emptyHalfTabIDs`
        // and collapse to `[nil]` when every tab in the window closes.
        for emptyFirst in [true, false] {
            let w = WindowID()
            let empty = TabID(), x = TabID(), y = TabID()
            let splitID = UUID()
            let panes: [TabID?] = emptyFirst ? [empty, x] : [x, empty]
            let splitTabs = emptyFirst ? [empty, x] : [x, empty]
            let entries = [
                TabEntry(id: empty, url: nil, createdAt: clock.now),
                TabEntry(id: x, url: url("x"), createdAt: clock.now),
                TabEntry(id: y, url: url("y"), createdAt: clock.now),
            ]
            let (batchStore, seqStore) = makeSeededPair(
                windows: [
                    WindowSession(
                        id: w, tabIDs: splitTabs + [y], panes: panes, focusedPane: 0,
                        splits: [TabSplit(id: splitID, tabs: splitTabs, focused: 0)]
                    ),
                ],
                tabs: entries
            )
            #expect(batchStore.emptyHalfTabIDs.contains(empty))
            batchStore.close([x, empty, y])
            seqStore.close(x)
            seqStore.close(empty)
            seqStore.close(y)
            #expect(batchStore.windows == seqStore.windows)
            #expect(batchStore.emptyHalfTabIDs == seqStore.emptyHalfTabIDs)
            #expect(batchStore.emptyHalfTabIDs.isEmpty)
            #expect(batchStore.windows[0].panes == [nil])
            #expect(batchStore.windows[0].focusedPane == 0)
        }

        // 7. Malformed duplicate IDs (within one window and across two windows) fall back cleanly
        // to sequential replacement semantics.
        do {
            let a = TabID(), b = TabID(), c = TabID(), d = TabID()
            let entries = [
                TabEntry(id: a, url: url("a"), createdAt: clock.now),
                TabEntry(id: b, url: url("b"), createdAt: clock.now),
                TabEntry(id: a, url: url("a"), createdAt: clock.now),
                TabEntry(id: c, url: url("c"), createdAt: clock.now),
                TabEntry(id: d, url: url("d"), createdAt: clock.now),
            ]
            let (batchStore, seqStore) = makeSeededPair(windows: [], tabs: entries)
            let batchWin = batchStore.windows[0].id
            let seqWin = seqStore.windows[0].id
            batchStore.select(b)
            seqStore.select(b)
            batchStore.close([b, d])
            seqStore.close(b)
            seqStore.close(d)
            #expect(batchStore.selectedTabID(in: batchWin) == seqStore.selectedTabID(in: seqWin))
            #expect(batchStore.windows[0].tabIDs == seqStore.windows[0].tabIDs)

            // Cross-window reused ID: A lives in window 1's list and is overwritten in window 2.
            let w1 = WindowID(), w2 = WindowID()
            let ca = TabID(), cb = TabID(), cc = TabID()
            let (cbatch, cseq) = makeSeededPair(windows: [
                WindowSession(id: w1, tabIDs: [], panes: [nil], focusedPane: 0),
                WindowSession(id: w2, tabIDs: [], panes: [nil], focusedPane: 0),
            ])
            for store in [cbatch, cseq] {
                _ = store.open(url("b"), in: w1, id: cb)
                _ = store.open(url("a"), in: w1, inBackground: true, id: ca)
                _ = store.open(url("c"), in: w1, inBackground: true, id: cc)
                _ = store.open(url("a2"), in: w2, id: ca)
                store.select(cb)
            }
            cbatch.close([ca, cb])
            cseq.close(ca)
            cseq.close(cb)
            #expect(cbatch.windows == cseq.windows)
            #expect(cbatch.selectedTabID(in: w1) == cc)
        }
    }
}

