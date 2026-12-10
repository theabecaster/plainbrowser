import BrowserCore
import Foundation
@testable import ShellUI
import Storage
import Testing

/// Tabs opened before the saved session is read (a link from another app at launch, or a slow
/// first database open) are written once the session is in, with no further change needed, and a
/// save on leaving waits for that read: ending the app right after leaving never loses them.
@MainActor @Suite struct AppTabsLoadTests {
    @Test func tabsOpenedBeforeTheLoadAreWrittenWhenItEnds() async throws {
        let database = try AppDatabase.inMemory()
        let app = AppTabs(database: { database })
        let window = app.claim(saved: nil)
        let tab = app.store.open(URL(string: "https://example.com/launch"), in: window)
        await app.load()
        // What leaving the app does (`BrowserSession.saveTabs`): no change came after the load.
        await app.flush()
        let saved = try await database.loadTabSession()
        #expect(saved.tabs.map(\.id) == [tab])
        #expect(saved.windows.first?.tabIDs == [tab])
    }

    @Test func aSaveOnLeavingWaitsForTheLoad() async throws {
        let database = try AppDatabase.inMemory()
        let gate = Gate()
        // The database opens only once the save on leaving has begun.
        let app = AppTabs(database: {
            await gate.wait()
            return database
        })
        let window = app.claim(saved: nil)
        let tab = app.store.open(URL(string: "https://example.com/launch"), in: window)
        let load = Task { await app.load() }
        await Task.yield()
        let save = Task { await app.flush() }
        await Task.yield()
        await gate.open()
        await save.value
        await load.value
        let saved = try await database.loadTabSession()
        #expect(saved.tabs.map(\.id) == [tab])
    }
}

/// Holds its waiters until `open()`.
private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}
