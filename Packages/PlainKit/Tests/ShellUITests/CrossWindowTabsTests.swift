#if canImport(UIKit)
import BrowserCore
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

    private func drainMainQueue() async {
        for _ in 0..<3 {
            await Task.yield()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    /// Waits for `engine`'s lists to report a change after which `condition` holds (an archive
    /// count lands off the main thread, then reports); the suite's time limit bounds it.
    private func wait(_ engine: EngineTabs, until condition: @escaping () -> Bool) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            var resumed = false
            func check() {
                guard !resumed, condition() else { return }
                resumed = true
                engine.onChange = nil
                done.resume()
            }
            engine.onChange = { check() }
            check()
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
