import Foundation
@testable import TabGalleryUI
import Testing

/// The strip's and the sidebar's entries: a split's two tabs are one entry
/// (docs/research/split-tab-entry.md).
@MainActor
@Suite struct TabListEntriesTests {
    func item(_ name: String) -> TabGalleryItem {
        TabGalleryItem(id: UUID(), title: name, url: URL(string: "https://\(name).example/"))
    }

    @Test func withoutSplitsEveryTabIsAnEntry() {
        let tabs = ["a", "b", "c"].map(item)
        let entries = TabListEntries.make(tabs: tabs, splits: [])
        #expect(entries.map(\.id) == tabs.map(\.id))
        #expect(entries.allSatisfy { $0.tabs.count == 1 })
    }

    @Test func aSplitIsOneEntryAtItsFirstTabsPlace() {
        let tabs = ["a", "b", "c", "d"].map(item)
        let split = TabListSplit(id: UUID(), left: tabs[1].id, right: tabs[2].id, focused: 1, isOnScreen: true)
        let entries = TabListEntries.make(tabs: tabs, splits: [split])
        #expect(entries.map(\.id) == [tabs[0].id, split.id, tabs[3].id])
        #expect(entries[1].tabs.map(\.id) == [tabs[1].id, tabs[2].id])
        #expect(entries[1].primaryTabID == tabs[2].id, "the focused half")
        #expect(entries[1].contains(tabs[1].id))
    }

    @Test func leftAndRightFollowTheSplitNotTheList() {
        let tabs = ["a", "b"].map(item)
        let split = TabListSplit(id: UUID(), left: tabs[1].id, right: tabs[0].id, focused: 0, isOnScreen: false)
        let entries = TabListEntries.make(tabs: tabs, splits: [split])
        #expect(entries.count == 1)
        #expect(entries[0].tabs.map(\.id) == [tabs[1].id, tabs[0].id])
        #expect(entries[0].primaryTabID == tabs[1].id)
    }

    @Test func aSplitWithAHalfThatIsNotListedStaysTwoTabs() {
        // An empty tab is never listed: the page beside it is a normal tab.
        let tabs = ["a", "b"].map(item)
        let split = TabListSplit(id: UUID(), left: tabs[0].id, right: UUID(), focused: 0, isOnScreen: true)
        #expect(TabListEntries.make(tabs: tabs, splits: [split]).map(\.id) == tabs.map(\.id))
    }

    @Test func halvesApartInTheListStandAtTheFirstOfThem() {
        // A pinned half and an unpinned one can't sit together.
        let tabs = ["a", "b", "c"].map(item)
        let split = TabListSplit(id: UUID(), left: tabs[2].id, right: tabs[0].id, focused: 0, isOnScreen: false)
        #expect(TabListEntries.make(tabs: tabs, splits: [split]).map(\.id) == [split.id, tabs[1].id])
    }

    @Test func aTabIsInOneEntryOnly() {
        let tabs = ["a", "b", "c"].map(item)
        let first = TabListSplit(id: UUID(), left: tabs[0].id, right: tabs[1].id, focused: 0, isOnScreen: false)
        let second = TabListSplit(id: UUID(), left: tabs[1].id, right: tabs[2].id, focused: 0, isOnScreen: false)
        #expect(TabListEntries.make(tabs: tabs, splits: [first, second]).map(\.id) == [first.id, tabs[2].id])
    }

    @Test func aMovedEntryLandsAtATabIndex() {
        let tabs = ["a", "b", "c", "d"].map(item)
        let split = TabListSplit(id: UUID(), left: tabs[1].id, right: tabs[2].id, focused: 0, isOnScreen: false)
        let entries = TabListEntries.make(tabs: tabs, splits: [split])
        // d dragged before the split, then to the end; the split dragged to the end.
        let ids = tabs.map(\.id)
        #expect(TabListEntries.tabIndex(forEntry: tabs[3].id, movedTo: 1, in: entries, tabs: ids) == 1)
        #expect(TabListEntries.tabIndex(forEntry: tabs[3].id, movedTo: 2, in: entries, tabs: ids) == 3)
        #expect(TabListEntries.tabIndex(forEntry: split.id, movedTo: 2, in: entries, tabs: ids) == 2)
        #expect(TabListEntries.tabIndex(forEntry: split.id, movedTo: 0, in: entries, tabs: ids) == 0)
    }

    @Test func aMoveBesideASplitWhoseHalvesStandApartGoesByItsNeighbour() {
        // P (pinned) is paired with B: the list is P, A, C, B, D and the entries P|B, A, C, D.
        let tabs = ["p", "a", "c", "b", "d"].map(item)
        let split = TabListSplit(id: UUID(), left: tabs[0].id, right: tabs[3].id, focused: 0, isOnScreen: false)
        let entries = TabListEntries.make(tabs: tabs, splits: [split])
        #expect(entries.map(\.id) == [split.id, tabs[1].id, tabs[2].id, tabs[4].id])
        // D before C: just before C among P, A, C, B.
        #expect(TabListEntries.tabIndex(forEntry: tabs[4].id, movedTo: 2, in: entries, tabs: tabs.map(\.id)) == 2)
    }

    @Test func menuTitlesAreCut() {
        let short = TabGalleryItem(id: UUID(), title: "Plain", url: nil)
        #expect(TabListEntries.menuTitle(short) == "Plain")
        let long = TabGalleryItem(id: UUID(), title: "A very long title that would wrap a menu item twice", url: nil)
        let cut = TabListEntries.menuTitle(long)
        #expect(cut.count <= 24)
        #expect(cut.hasSuffix("…"))
    }

    @Test func voiceOverReadsBothTitlesAndTheFocusedHalf() {
        let left = TabGalleryItem(id: UUID(), title: "News", url: nil)
        let right = TabGalleryItem(id: UUID(), title: "Mail", url: nil)
        let shown = TabListSplit(id: UUID(), left: left.id, right: right.id, focused: 1, isOnScreen: true)
        #expect(TabListEntries.accessibilityLabel(left: left, right: right, isPrivate: false) == "Split, News and Mail")
        #expect(TabListEntries.accessibilityLabel(left: left, right: right, isPrivate: true) == "Private, Split, News and Mail")
        #expect(TabListEntries.accessibilityValue(shown, left: left, right: right) == "Selected, Mail focused")
        var parked = shown
        parked.isOnScreen = false
        #expect(TabListEntries.accessibilityValue(parked, left: left, right: right) == nil)
    }
}
