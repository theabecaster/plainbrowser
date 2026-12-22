@testable import BrowserCore
import Foundation
import Testing

/// Profiles in `TabStore`: each profile's own tab list inside a window, the window's profile
/// following the tab on screen, and deletion (docs/decisions.md, "Profiles, no tab groups").
@MainActor
@Suite struct TabStoreProfilesTests {
    let clock = TestClock()
    let persistence = RecordingPersistence()

    func makeStore(_ session: TabSession = .empty) -> TabStore {
        let clock = clock
        return TabStore(session: session, persistence: persistence, now: { clock.now })
    }

    func url(_ name: String) -> URL { URL(string: "https://\(name).example/")! }

    @Test func personalAlwaysComesFirst() {
        #expect(makeStore().profiles == [.personal])
        let work = Profile(name: "Work")
        let renamed = Profile(id: Profile.defaultID, name: "Home")
        let store = makeStore(TabSession(profiles: [work, renamed, work]))
        #expect(store.profiles == [renamed, work])
    }

    @Test func profilesFromAnotherDeviceJoinAndClashingNamesSeparateTheSameEverywhere() {
        let store = makeStore()
        let mine = store.addProfile(named: "Work")!
        let theirs = Profile(id: UUID(), name: "Work")
        #expect(store.applyRemoteProfiles([theirs]))
        #expect(store.profiles.count == 3)
        // The larger id gets the number, so every device names the two the same way.
        let numbered = mine.uuidString > theirs.id.uuidString ? mine : theirs.id
        #expect(store.profiles.first { $0.id == numbered }?.name == "Work 2")
        // A rename from there lands; the same list again changes nothing.
        #expect(store.applyRemoteProfiles([Profile(id: theirs.id, name: "Job")]))
        #expect(store.profiles.first { $0.id == theirs.id }?.name == "Job")
        #expect(!store.applyRemoteProfiles([Profile(id: theirs.id, name: "Job")]))
    }

    @Test func namesAreCleanedAndUnique() throws {
        let store = makeStore()
        #expect(store.addProfile(named: "   ") == nil)
        let work = try #require(store.addProfile(named: "  Side   project  "))
        #expect(store.profile(work)?.name == "Side project")
        #expect(store.addProfile(named: "side PROJECT") == nil, "case-insensitive duplicate")
        #expect(store.addProfile(named: "personal") == nil)
        #expect(!store.renameProfile(work, to: "Personal"))
        #expect(store.renameProfile(work, to: "Work"))
        #expect(store.renameProfile(Profile.defaultID, to: "Home"))
        #expect(store.profiles.map(\.name) == ["Home", "Work"])
        let long = String(repeating: "x", count: 40)
        let third = try #require(store.addProfile(named: long))
        #expect(store.profile(third)?.name.count == FixedChoices.profileNameLimit)
    }

    @Test func profilesStopAtTheLimit() {
        let store = makeStore()
        for number in 1 ..< FixedChoices.maxProfiles { #expect(store.addProfile(named: "P\(number)") != nil) }
        #expect(!store.canAddProfile)
        #expect(store.addProfile(named: "One more") == nil)
    }

    @Test func eachProfileListsItsOwnTabsAndTheWindowFollowsTheTabOnScreen() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a"))
        let work = try #require(store.addProfile(named: "Work"))
        #expect(store.profileID(of: window) == Profile.defaultID, "adding switches nothing")
        let b = store.open(url("b"), profile: work)
        #expect(store.tabs[b]?.profileID == work)
        #expect(store.profileID(of: window) == work, "showing a Work tab makes the window Work")
        let c = store.open(url("c"))
        #expect(store.tabs[c]?.profileID == work, "new tabs open in the window's profile")
        #expect(store.tabs(in: window).map(\.id) == [b, c])
        #expect(store.tabs(in: window, profile: Profile.defaultID).map(\.id) == [a])
        let child = store.open(url("d"), opener: a, inBackground: true)
        #expect(store.tabs[child]?.profileID == Profile.defaultID, "a link keeps its opener's profile")
        store.select(a, pickingProfile: true)
        #expect(store.profileID(of: window) == Profile.defaultID)
        let secret = store.open(url("p"), isPrivate: true)
        #expect(store.profileID(of: window) == Profile.defaultID, "a private tab changes no profile")
        #expect(store.tabs(in: window, private: true).map(\.id) == [secret])
    }

    /// A split pairs one profile's tabs (D9): another profile's tab never opens a split, and never
    /// moves the window to its profile (F14).
    @Test func aTabOfAnotherProfileNeverOpensASplit() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let work = try #require(store.addProfile(named: "Work"))
        let a = store.open(url("a"))
        let w = store.open(url("w"), inBackground: true, profile: work)
        store.split(window, showing: w)
        #expect(store.windows[0].panes == [a])
        #expect(store.profileID(of: window) == Profile.defaultID)
        store.select(w, pickingProfile: true)
        #expect(store.windows[0].panes == [w], "picked in the switcher: shows alone")
        #expect(store.profileID(of: window) == work)
    }

    /// F14 of the tab model: the window's profile changes only by an explicit pick.
    @Test func theWindowsProfileChangesOnlyByAnExplicitPick() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a"))
        let work = try #require(store.addProfile(named: "Work"))
        let w = store.open(url("w"), inBackground: true, profile: work)
        store.select(w)
        #expect(store.windows[0].panes == [a], "a plain select of another profile's tab is refused")
        #expect(store.profileID(of: window) == Profile.defaultID)
        store.select(w, pane: 0)
        #expect(store.windows[0].panes == [a])
        // A late popup of the Work page opens in the background, in Work.
        let popup = store.open(url("popup"), opener: w)
        #expect(store.tabs[popup]?.profileID == work)
        #expect(store.windows[0].panes == [a] && store.profileID(of: window) == Profile.defaultID)
        // New Tab in Work's list (the switcher names the profile): the pick.
        let n = store.open(profile: work)
        #expect(store.windows[0].panes == [n] && store.profileID(of: window) == work)
    }

    /// An undo brings back only a close of the profile asked for; another profile's stays on the
    /// stack, and a batch's tabs show only in a window of their profile.
    @Test func reopenNeverMovesAWindowToAnotherProfile() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let a = store.open(url("a"))
        let work = try #require(store.addProfile(named: "Work"))
        let w = store.open(url("w"), inBackground: true, profile: work)
        store.close(w)
        let batch = try #require(store.recentlyClosed.last?.id)
        #expect(store.closedBatch(batch, holds: work) && !store.closedBatch(batch, holds: Profile.defaultID))
        #expect(store.reopenClosed(batch, fallbackWindow: window, profile: Profile.defaultID).isEmpty)
        #expect(store.recentlyClosed.last?.id == batch, "it stays for Work's Reopen Closed Tab")
        // From Work's list in the switcher: the card is back in that list, unseen; the window keeps
        // Personal until the card is opened (owner, 2026-12-01).
        #expect(store.reopenClosed(batch, fallbackWindow: window, profile: work, inBackground: true) == [w])
        #expect(store.windows[0].panes == [a] && store.profileID(of: window) == Profile.defaultID)
        #expect(store.tabs(in: window, profile: work).map(\.id) == [w])
        // A Work close reopened from another window comes back to its own window, which is
        // Personal: it is back in Work's list there, not shown.
        store.close(w)
        let again = try #require(store.recentlyClosed.last?.id)
        let other = store.addWindow()
        #expect(store.reopenClosed(again, fallbackWindow: other, profile: work) == [w])
        #expect(store.windows[0].panes == [a] && store.profileID(of: window) == Profile.defaultID)
        #expect(store.tabs(in: window, profile: work).map(\.id).contains(w))
    }

    /// A closed window's batch holds both profiles' tabs: Reopen from a Personal window brings it
    /// back and shows a Personal tab, never the Work one that was focused.
    @Test func aMixedBatchShowsATabOfTheWindowsProfile() throws {
        let store = makeStore()
        let first = store.windows[0].id
        store.open(url("keep"))
        let work = try #require(store.addProfile(named: "Work"))
        let second = store.addWindow()
        let p = store.open(url("p"), in: second)
        let w = store.open(url("w"), in: second, profile: work)
        #expect(store.profileID(of: second) == work)
        store.closeWindow(second)
        let batch = try #require(store.recentlyClosed.last?.id)
        let back = store.reopenClosed(batch, fallbackWindow: first, profile: Profile.defaultID)
        #expect(Set(back) == [p, w])
        #expect(store.windows[0].panes == [p] && store.profileID(of: first) == Profile.defaultID)
        // The reverse: asked from Work's list, Work's tab still never takes a Personal window; the
        // batch's Personal tab shows (it was focused).
        let third = store.addWindow()
        store.select(p, pickingProfile: true)
        store.mergeWindow(first, into: third)
        store.open(url("q"), in: third)
        let fourth = store.addWindow()
        let w2 = store.open(url("w2"), in: fourth, profile: work)
        let p2 = store.open(url("p2"), in: fourth, profile: Profile.defaultID)
        store.select(p2, pickingProfile: true)
        store.closeWindow(fourth)
        let mixed = try #require(store.recentlyClosed.last?.id)
        #expect(Set(store.reopenClosed(mixed, fallbackWindow: third, profile: work)) == [w2, p2])
        #expect(store.window(third)?.selectedTabID == p2 && store.profileID(of: third) == Profile.defaultID)
    }

    /// W14a (bug audit): a closed window's batch counts for every profile it holds, not only its
    /// first tab's: Reopen Closed Tab in a Work list finds it and shows Work's tab.
    @Test func aClosedWindowsBatchReopensForEachOfItsProfiles() throws {
        let store = makeStore()
        let first = store.windows[0].id
        store.open(url("keep"))
        let work = try #require(store.addProfile(named: "Work"))
        let workWindow = store.addWindow()
        let mine = store.open(url("mine"), in: workWindow, profile: work)
        #expect(store.profileID(of: workWindow) == work)
        let second = store.addWindow()
        let p = store.open(url("p"), in: second)
        let w = store.open(url("w"), in: second, inBackground: true, profile: work)
        store.closeWindow(second)
        #expect(store.recentlyClosed.last?.tabs.first?.entry.id == p, "the batch's first tab is Personal's")
        #expect(store.lastClosedBatch(in: work)?.tabs.contains { $0.entry.id == w } == true)
        let back = store.reopenLastClosed(in: work, window: workWindow)
        #expect(Set(back) == [p, w])
        #expect(store.window(workWindow)?.selectedTabID == w, "Work's tab shows in the Work window")
        #expect(store.tabs[mine] != nil && store.profileID(of: first) == Profile.defaultID)
    }

    /// A window whose page is another profile's than the saved one (a link's tab made before the
    /// saved tabs were read) takes the page's profile: New Tab never disagrees with the page.
    @Test func aLoadedWindowTakesItsPagesProfile() throws {
        let work = Profile(name: "Work")
        let page = TabEntry(url: url("a"), profileID: Profile.defaultID, createdAt: clock.now)
        let session = TabSession(
            windows: [WindowSession(id: WindowID(), tabIDs: [page.id], panes: [page.id], focusedPane: 0, profileID: work.id)],
            tabs: [page], profiles: [.personal, work]
        )
        let store = makeStore(session)
        #expect(store.profileID(of: store.windows[0].id) == Profile.defaultID)
    }

    @Test func closingATabShowsOneOfTheSameProfile() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let work = try #require(store.addProfile(named: "Work"))
        let a = store.open(url("a"))
        let b = store.open(url("b"), profile: work)
        _ = store.open(url("c"))
        store.select(b)
        store.close(b)
        // `c` is Work's; `a` is Personal's and sits before b.
        #expect(store.tabs[store.selectedTabID(in: window)!]?.profileID == work)
        store.close(store.selectedTabID(in: window)!)
        #expect(store.selectedTabID(in: window) == nil, "never another profile's page")
        #expect(store.tabs[a] != nil)
    }

    @Test func moveReordersOnlyInsideTheProfile() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let work = try #require(store.addProfile(named: "Work"))
        let a = store.open(url("a"))
        let w1 = store.open(url("w1"), profile: work)
        let b = store.open(url("b"), profile: Profile.defaultID)
        let w2 = store.open(url("w2"), profile: work)
        store.move(w2, to: 0)
        #expect(store.tabs(in: window, profile: work).map(\.id) == [w2, w1])
        #expect(store.tabs(in: window, profile: Profile.defaultID).map(\.id) == [a, b])
        #expect(store.windows[0].tabIDs == [a, w2, b, w1])
    }

    /// A place among the shown tabs (an empty one left out) with another profile's tabs between
    /// them, and a pinned tab dragged to the end: it stays in its profile and its pinned group.
    @Test func moveAmongShownTabsKeepsProfilesAndPins() throws {
        let store = makeStore()
        let work = try #require(store.addProfile(named: "Work"))
        let a = store.open(url("a"))
        let w1 = store.open(url("w1"), profile: work)
        let b = store.open(url("b"), profile: Profile.defaultID)
        let hidden = store.open(profile: Profile.defaultID)
        let w2 = store.open(url("w2"), profile: work)
        let c = store.open(url("c"), profile: Profile.defaultID)
        func personal() -> [TabID] { store.windows[0].tabIDs.filter { store.tabs[$0]?.profileID == Profile.defaultID && $0 != hidden } }
        store.move(a, to: 2, among: personal())
        #expect(personal() == [b, c, a])
        #expect(store.windows[0].tabIDs.filter { store.tabs[$0]?.profileID == work } == [w1, w2], "Work's tabs keep their order")
        store.setPinned(true, for: c)
        #expect(personal() == [c, b, a])
        store.move(c, to: 2, among: personal())
        #expect(personal() == [c, b, a], "a pinned tab can't leave the pinned group")
    }

    @Test func closeAllClosesOneProfile() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let work = try #require(store.addProfile(named: "Work"))
        let a = store.open(url("a"))
        _ = store.open(url("w1"), profile: work)
        _ = store.open(url("w2"), profile: work)
        store.closeAllTabs(in: window, profile: work)
        #expect(store.tabs(in: window, profile: work).isEmpty)
        #expect(store.tabs(in: window, profile: Profile.defaultID).map(\.id) == [a])
        #expect(store.lastClosedBatch(in: work)?.tabs.count == 2)
        #expect(store.lastClosedBatch(in: Profile.defaultID) == nil)
    }

    @Test func reopenStaysInTheProfile() throws {
        let store = makeStore()
        let work = try #require(store.addProfile(named: "Work"))
        let a = store.open(url("a"))
        let w = store.open(url("w"), profile: work)
        store.close(a)
        store.close(w)
        // Reopen in Personal brings back Personal's close, not the newer Work one.
        #expect(store.reopenLastClosed(in: Profile.defaultID) == [a])
        #expect(store.reopenLastClosed(in: Profile.defaultID).isEmpty)
        #expect(store.reopenLastClosed(in: work) == [w])
    }

    @Test func deletingAProfileTakesItsTabsAndMovesTheWindowToPersonal() throws {
        let store = makeStore()
        let window = store.windows[0].id
        let work = try #require(store.addProfile(named: "Work"))
        let a = store.open(url("a"))
        let w1 = store.open(url("w1"), profile: work)
        let w2 = store.open(url("w2"), profile: work)
        store.close(w2)
        let secret = store.open(url("p"), isPrivate: true)
        store.select(w1)
        let removed = store.deleteProfile(work)
        #expect(removed == [w1])
        #expect(store.profiles == [.personal])
        #expect(store.tabs[w1] == nil)
        #expect(store.tabs[secret] != nil, "private tabs are no profile's data")
        #expect(store.profileID(of: window) == Profile.defaultID)
        #expect(store.selectedTabID(in: window) == a, "the pane shows Personal's latest tab")
        #expect(store.lastClosedBatch(in: work) == nil)
        #expect(store.recentlyClosed.isEmpty)
        #expect(persistence.recorded.contains(.deleteProfile(work)))
        #expect(persistence.lastSession?.profiles == [.personal])
        #expect(store.deleteProfile(Profile.defaultID).isEmpty, "Personal stays")
    }

    @Test func aSessionKeepsProfilesAndDropsTabsOfMissingOnes() throws {
        let store = makeStore()
        let work = try #require(store.addProfile(named: "Work"))
        _ = store.open(url("a"))
        let w = store.open(url("w"), profile: work)
        var saved = try #require(persistence.lastSession)
        #expect(saved.windows[0].profileID == work)
        let restored = makeStore(saved)
        #expect(restored.profiles.map(\.name) == ["Personal", "Work"])
        #expect(restored.profileID(of: restored.windows[0].id) == work)
        #expect(restored.tabs[w]?.profileID == work)
        saved.profiles = []
        let orphaned = makeStore(saved)
        #expect(orphaned.tabs[w] == nil, "a gone profile's tab never shows up in Personal")
        #expect(orphaned.profileID(of: orphaned.windows[0].id) == Profile.defaultID)
    }

    @Test func archiveRestoreKeepsTheProfile() throws {
        let store = makeStore()
        let work = try #require(store.addProfile(named: "Work"))
        let entry = TabEntry(url: url("old"), profileID: work, createdAt: clock.now)
        let id = try #require(store.restoreArchived(entry))
        #expect(store.tabs[id]?.profileID == work)
        #expect(store.profileID(of: store.windows[0].id) == work)
    }

    @Test func galleryRulesForProfiles() {
        var state = GalleryState()
        state.listCount = 1
        #expect(!GalleryRules(state).more, "no profiles in this data source")
        state.profileCount = 1
        #expect(GalleryRules(state).newProfile)
        #expect(GalleryRules(state).more)
        #expect(!GalleryRules(state).profileSwitcher)
        state.profileCount = 2
        #expect(!GalleryRules(state).newProfile, "it moves to the switcher's menu")
        #expect(GalleryRules(state).profileSwitcher)
        state.isPrivateList = true
        #expect(!GalleryRules(state).profileSwitcher)
        #expect(!GalleryRules(state).newProfile)
    }

    /// Two profiles, one card, nothing closed or archived: More's only item is On Other Devices,
    /// and More shows for it (docs/state-rules.md: "Shown when its menu has at least one item").
    @Test func galleryMoreShowsForOnOtherDevicesAlone() {
        var state = GalleryState()
        state.listCount = 1
        state.closableCount = 1
        state.profileCount = 2
        state.canSearch = true
        #expect(!GalleryRules(state).more, "nothing in the menu")
        state.hasOtherDevices = true
        #expect(GalleryRules(state).otherDevices)
        #expect(GalleryRules(state).more, "On Other Devices is an item")
        state.isPrivateList = true
        #expect(!GalleryRules(state).otherDevices, "never over private tabs")
        #expect(GalleryRules(state).more, "Close All Private Tabs")
        state.closableCount = 0
        #expect(!GalleryRules(state).more)
    }
}
