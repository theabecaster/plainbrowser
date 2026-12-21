#if canImport(UIKit)
import BrowserCore
@testable import FeatureUI
import Foundation
@testable import ShellUI
import Storage
import Testing
import UIKit
@testable import WebEngine

/// Two windows (iPad) over one tab store, and profiles: what one window changes, the other
/// follows (W14 of the 2026-12-20 bug audit).
@MainActor @Suite(.timeLimit(.minutes(1))) struct CrossWindowTabsTests {
    init() { MainHeartbeat.start() }

    private func url(_ name: String) -> URL { URL(string: "https://\(name).example.invalid/")! }

    private func makeWindows(_ count: Int) async throws -> (database: AppDatabase, engines: [EngineTabs]) {
        let database = try AppDatabase.inMemory()
        let app = AppTabs(database: { database })
        let pool = WebViewPool(dataStore: .nonPersistent(), sessionCookies: { _ in nil })
        var engines: [EngineTabs] = []
        for index in 0..<count {
            engines.append(EngineTabs(pool: pool, app: app, database: { database }, tabStates: nil, isNewWindow: index > 0))
        }
        for engine in engines { _ = await engine.restoreSession() }
        return (database, engines)
    }

    /// Waits for `engine`'s lists to report a change after which `condition` holds (an archive
    /// count lands off the main thread, then reports); the suite's time limit bounds it.
    private func wait(_ engine: EngineTabs, until condition: @escaping () -> Bool) async {
        var waiter: CheckedContinuation<Void, Never>?
        engine.onChange = {
            guard condition(), let resume = waiter else { return }
            waiter = nil
            resume.resume()
        }
        defer { engine.onChange = nil }
        while !condition() {
            await withCheckedContinuation { waiter = $0 }
        }
    }

    /// W14b: a list that holds only its untouched fallback has no tab of the user's: it is no
    /// other profile's tab for Tabs to open on.
    @Test func anotherProfilesLoneFallbackIsNoTab() async throws {
        let (_, engines) = try await makeWindows(1)
        let engine = engines[0]
        let page = engine.newTab(url: url("a"))
        let work = try #require(engine.addProfile(named: "Work"))
        _ = engine.newFallbackTab(isPrivate: false, profile: work)
        engine.select(page, pickingProfile: true)
        #expect(engine.activeProfile == Profile.defaultID)
        #expect(engine.otherProfilesTabCount == 0)
        #expect(engine.profileWithLatestTab == nil)
        // A Work tab of the user's counts.
        let mine = engine.newTab(url: url("w"), inBackground: true, profile: work)
        #expect(engine.otherProfilesTabCount == 1)
        #expect(engine.profileWithLatestTab == work)
        #expect(engine.entry(mine.id) != nil)
    }

    /// W14c: Reopen in window B brings a tab back to window A, still open, and the store shows
    /// it there: window A is asked to show it through its own path, so its screen follows.
    @Test func aReopenThatShowsATabInAnotherWindowAsksThatWindow() async throws {
        let (_, engines) = try await makeWindows(2)
        let (a, b) = (engines[0], engines[1])
        #expect(a.windowID != b.windowID)
        _ = a.newTab(url: url("a1"))
        let a2 = a.newTab(url: url("a2"))
        _ = b.newTab(url: url("b1"))
        a.close(a2.id)
        var asked: [TabID] = []
        a.onShowRequest = { id in
            asked.append(id)
            return true
        }
        var askedB: [TabID] = []
        b.onShowRequest = { id in
            askedB.append(id)
            return true
        }
        let back = b.reopenLastClosed()
        #expect(back == [a2.id])
        #expect(a.store.windowID(of: a2.id) == a.windowID)
        #expect(a.store.selectedTabID(in: a.windowID) == a2.id)
        #expect(asked == [a2.id])
        #expect(askedB.isEmpty)
    }

    /// W14d: both windows' archive lists were read before either restored the tab. Window B's
    /// restore makes no second engine tab: the tab stays window A's, and A is asked to show it.
    @Test func aTabRestoredInOneWindowIsNotRestoredAgainInAnother() async throws {
        let (_, engines) = try await makeWindows(2)
        let (a, b) = (engines[0], engines[1])
        _ = a.newTab(url: url("a1"))
        _ = b.newTab(url: url("b1"))
        let archived = ArchivedTab(entry: TabEntry(url: url("old"), title: "Old", createdAt: Date()), archivedAt: Date())
        var asked: [TabID] = []
        a.onShowRequest = { id in
            asked.append(id)
            return true
        }
        guard case .here(let tab) = a.restoreArchived(archived) else {
            Issue.record("window A restores the tab")
            return
        }
        guard case .elsewhere = b.restoreArchived(archived) else {
            Issue.record("window B finds it back in window A")
            return
        }
        #expect(b.existingTab(tab.id) == nil, "no second engine tab")
        #expect(a.existingTab(tab.id) === tab)
        #expect(a.store.windowID(of: tab.id) == a.windowID)
        #expect(b.entries(private: false).map(\.id).contains(tab.id) == false)
        #expect(asked == [tab.id])
    }

    /// A row deleted in window A and then tapped in window B's stale list brings nothing back.
    @Test func aTabDeletedInOneWindowIsNotRestoredInAnother() async throws {
        let (_, engines) = try await makeWindows(2)
        let (a, b) = (engines[0], engines[1])
        let archived = ArchivedTab(entry: TabEntry(url: url("old"), createdAt: Date()), archivedAt: Date())
        a.deleteArchived([archived.id])
        guard case .gone = b.restoreArchived(archived) else {
            Issue.record("a deleted tab stays gone")
            return
        }
        #expect(b.store.tabs[archived.id] == nil)
        #expect(b.existingTab(archived.id) == nil)
    }

    /// Codex's finding on fix-tabs-windows: an Archived Tabs list open in window B follows the
    /// archive when window A restores from it, so it never keeps a row that left it.
    @Test func anOpenArchiveListFollowsAnotherWindowsRestore() async throws {
        let (database, engines) = try await makeWindows(2)
        let (a, b) = (engines[0], engines[1])
        let entry = TabEntry(url: url("old"), title: "Old", createdAt: Date())
        let kept = TabEntry(url: url("kept"), title: "Kept", createdAt: Date())
        database.tabSession.enqueue(.archive([entry, kept], at: Date()))
        let model = ArchiveModel(
            store: ProfileArchive(database: database, profile: b.activeProfile), onRestore: { _ in }, onDelete: { _ in }
        )
        b.onArchiveChange = { model.archiveChanged() }
        await model.load()
        #expect(Set(model.rows.map(\.id)) == [entry.id, kept.id])

        let rows = try await database.archivedTabs()
        let archived = try #require(rows.first { $0.id == entry.id })
        a.restoreArchived(archived)
        await model.searchSettled()
        #expect(model.rows.map(\.id) == [kept.id])

        a.deleteArchived([kept.id])
        await model.searchSettled()
        #expect(model.isEmpty)
    }

    /// A prune in window A (each return, each move to the background) reaches window B's open
    /// archive lists, with automatic archiving off too.
    @Test func aPruneInOneWindowReachesAnotherWindowsArchiveLists() async throws {
        let (_, engines) = try await makeWindows(2)
        let (a, b) = (engines[0], engines[1])
        var changes = 0
        b.onArchiveChange = { changes += 1 }
        a.pruneArchive()
        #expect(changes == 1)
        await a.archiveIdleTabs(after: .never)
        #expect(changes == 2)
    }

    /// W14e: window A empties the archive; window B stops offering Archived Tabs.
    @Test func anArchiveEmptiedInOneWindowIsNotOfferedInAnother() async throws {
        let (database, engines) = try await makeWindows(2)
        let (a, b) = (engines[0], engines[1])
        let entry = TabEntry(url: url("old"), title: "Old", createdAt: Date())
        database.tabSession.enqueue(.archive([entry], at: Date()))
        a.refreshArchiveState()
        b.refreshArchiveState()
        await wait(a) { a.hasArchivedTabs }
        await wait(b) { b.hasArchivedTabs }
        #expect(a.hasArchivedTabs && b.hasArchivedTabs)

        a.deleteArchived([entry.id])
        await wait(a) { !a.hasArchivedTabs }
        await wait(b) { !b.hasArchivedTabs }
        #expect(!a.hasArchivedTabs)
        #expect(!b.hasArchivedTabs)
    }
}
#endif
