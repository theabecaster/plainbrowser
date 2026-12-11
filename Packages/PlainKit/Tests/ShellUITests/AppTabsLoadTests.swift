#if canImport(UIKit)
import BrowserCore
import Foundation
import PlainSQLite
@testable import ShellUI
@testable import Storage
import Testing
import WebEngine
import WebKit

/// Tabs opened before the saved session is read (a link from another app at launch, or a slow
/// first database open) are written once the session is in, with no further change needed, and a
/// save on leaving waits for that read: ending the app right after leaving never loses them. After
/// a read that failed nothing is written: a write would replace a saved session the store never got;
/// the session is read again in the foreground or on leaving, and the tabs opened meanwhile join it
/// and are written. Private tabs, kept apart, still come back, and a save on leaving waits for their
/// read too. A save whose background time ran out stops waiting, for a read or a slow write.
@MainActor @Suite struct AppTabsLoadTests {
    @Test func tabsOpenedBeforeTheLoadAreWrittenWhenItEnds() async throws {
        let database = try AppDatabase.inMemory()
        let kept = try await savedTab(in: database)
        let app = AppTabs(database: { database })
        let window = app.claim(saved: nil)
        let tab = app.store.open(URL(string: "https://example.com/launch"), in: window)
        await app.load()
        // What leaving the app does (`BrowserSession.saveTabs`): no change came after the load.
        await app.flush()
        let saved = try await database.loadTabSession()
        #expect(Set(saved.tabs.map(\.id)) == [kept, tab])
        #expect(Set(saved.windows.flatMap(\.tabIDs)) == [kept, tab])
    }

    @Test func leavingBeforeTheLoadStartedReadsAndWrites() async throws {
        let database = try AppDatabase.inMemory()
        let kept = try await savedTab(in: database)
        let app = AppTabs(database: { database })
        let window = app.claim(saved: nil)
        let tab = app.store.open(URL(string: "https://example.com/launch"), in: window)
        // The app leaves before the session's start asked for the read.
        await app.flush()
        #expect(app.isLoaded)
        let saved = try await database.loadTabSession()
        #expect(Set(saved.tabs.map(\.id)) == [kept, tab])
    }

    @Test func aSaveOnLeavingWaitsForTheLoad() async throws {
        let database = try AppDatabase.inMemory()
        let kept = try await savedTab(in: database)
        let gate = Gate()
        // The load stops in the database open until the gate opens.
        let app = AppTabs(database: {
            await gate.hold()
            return database
        })
        let window = app.claim(saved: nil)
        let tab = app.store.open(URL(string: "https://example.com/launch"), in: window)
        let load = Task { await app.load() }
        await gate.waitForArrival()
        let saved = Flag()
        let save = Task {
            await app.flush()
            saved.isSet = true
        }
        // The save reaches its wait for the write after the load (bounded: a save that never
        // gets there fails here, and the gate still opens below).
        for _ in 0..<10_000 where app.flushWaiters < 1 { await Task.yield() }
        #expect(app.flushWaiters == 1)
        let write = app.flushAfterLoad
        #expect(write != nil)
        #expect(!saved.isSet)
        // Leaving again meanwhile waits for the same write (its own background task holds until
        // it is done).
        let again = Flag()
        let second = Task {
            await app.flush()
            again.isSet = true
        }
        for _ in 0..<10_000 where app.flushWaiters < 2 && !again.isSet { await Task.yield() }
        #expect(app.flushWaiters == 2)
        #expect(app.flushAfterLoad == write)
        #expect(!again.isSet)
        #expect(!saved.isSet)
        await gate.open()
        await save.value
        await second.value
        #expect(saved.isSet && again.isSet)
        await load.value
        let session = try await database.loadTabSession()
        #expect(Set(session.tabs.map(\.id)) == [kept, tab])
    }

    @Test func aSaveWhoseTimeRanOutStopsWaitingAndTheWriteStillGoes() async throws {
        let database = try AppDatabase.inMemory()
        let kept = try await savedTab(in: database)
        let gate = Gate()
        let app = AppTabs(database: {
            await gate.hold()
            return database
        })
        let window = app.claim(saved: nil)
        let tab = app.store.open(URL(string: "https://example.com/launch"), in: window)
        let load = Task { await app.load() }
        await gate.waitForArrival()
        let ended = Flag()
        let save = Task {
            await app.flush()
            ended.isSet = true
        }
        for _ in 0..<10_000 where app.flushWaiters < 1 { await Task.yield() }
        #expect(app.flushWaiters == 1)
        let write = app.flushAfterLoad
        // The system's background time ran out (`BrowserSession.saveTabs` cancels its save): the
        // save stops waiting while the read is still held.
        save.cancel()
        for _ in 0..<10_000 where !ended.isSet { await Task.yield() }
        #expect(ended.isSet)
        #expect(app.flushWaiters == 0)
        // The write after the read still goes once it is in.
        await gate.open()
        await load.value
        await write?.value
        let session = try await database.loadTabSession()
        #expect(Set(session.tabs.map(\.id)) == [kept, tab])
    }

    @Test func aFailedReadWritesNothing() async throws {
        let database = try AppDatabase.inMemory()
        let kept = try await savedTab(in: database)
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let window = app.claim(saved: nil)
        _ = app.store.open(URL(string: "https://example.com/launch"), in: window)
        await app.load()
        #expect(!app.isLoaded)
        // A change after the failed read, and leaving: still nothing is written over it.
        _ = app.store.open(URL(string: "https://example.com/after"), in: window)
        await app.flush()
        try await database.writer.write { db in
            try db.execute(sql: #"DELETE FROM "\#(Schema.profile)" WHERE id = 'unreadable'"#)
        }
        let session = try await database.loadTabSession()
        #expect(session.tabs.map(\.id) == [kept], "the saved session was not replaced")
    }

    @Test func privateTabsComeBackAfterAFailedRead() async throws {
        let database = try AppDatabase.inMemory()
        _ = try await savedTab(in: database)
        let kept = SavedPrivateTab(
            id: UUID(), url: URL(string: "https://example.com/private")!, title: "Private",
            createdAt: Date(timeIntervalSince1970: 1), lastActiveAt: Date(timeIntervalSince1970: 2), interactionState: nil
        )
        #expect(await database.privateTabs.write([SavedPrivateWindow(id: UUID(), tabs: [kept])]))
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let window = app.claim(saved: nil)
        await app.load()
        // The private tabs are read on their own, after the load.
        await app.privateTabs.reading?.value
        #expect(app.store.tabs(in: window, private: true).map(\.id) == [kept.id])
    }

    @Test func aFailedReadStillEndsTheRestore() async throws {
        let database = try AppDatabase.inMemory()
        _ = try await savedTab(in: database)
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let engine = EngineTabs(
            pool: WebViewPool(dataStore: .nonPersistent(), sessionCookies: { _ in nil }), app: app,
            database: { database }, tabStates: nil
        )
        // A Show Tabs that waited for the saved tabs runs once the restore ends (`isRestoreDone`),
        // with them or, the read failed, without them; it never waits for good.
        #expect(await engine.restoreSession() == nil)
        #expect(engine.isRestoreDone)
        #expect(!engine.isSessionLoaded)
    }

    @Test func aFailedReadIsReadAgainInTheForegroundAndTheLaunchsTabsAreWritten() async throws {
        let database = try AppDatabase.inMemory()
        let kept = try await savedTab(in: database)
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let window = app.claim(saved: nil)
        let early = app.store.open(URL(string: "https://example.com/launch"), in: window)
        await app.load()
        #expect(!app.isLoaded)
        // Tabs opened and closed while the session is unread.
        let later = app.store.open(URL(string: "https://example.com/after"), in: window)
        let closed = app.store.open(URL(string: "https://example.com/closed"), in: window)
        app.store.close(closed)
        try await makeSessionReadable(database)
        // Back in the foreground (`BrowserSession.retrySessionRead`).
        await app.retryLoad()
        #expect(app.isLoaded)
        // Written with no further change: the store's own flush only waits for what is queued.
        await app.store.flush()
        let saved = try await database.loadTabSession()
        #expect(Set(saved.tabs.map(\.id)) == [kept, early, later])
        #expect(Set(saved.windows.flatMap(\.tabIDs)) == [kept, early, later])
        #expect(saved.recentlyClosed.flatMap { $0.tabs.map(\.entry.id) } == [closed], "a tab closed meanwhile stays reopenable")
    }

    @Test func leavingAfterAFailedReadReadsAgainAndWrites() async throws {
        let database = try AppDatabase.inMemory()
        let kept = try await savedTab(in: database)
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let window = app.claim(saved: nil)
        await app.load()
        #expect(!app.isLoaded)
        let later = app.store.open(URL(string: "https://example.com/after"), in: window)
        try await makeSessionReadable(database)
        // What leaving the app does (`BrowserSession.saveTabs`).
        await app.flush()
        #expect(app.isLoaded)
        let saved = try await database.loadTabSession()
        #expect(Set(saved.tabs.map(\.id)) == [kept, later])
    }

    @Test func aSessionReadLateReachesTheWindowWhoseRestoreEnded() async throws {
        let database = try AppDatabase.inMemory()
        let kept = try await savedTab(in: database)
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let engine = EngineTabs(
            pool: WebViewPool(dataStore: .nonPersistent(), sessionCookies: { _ in nil }), app: app,
            database: { database }, tabStates: nil
        )
        #expect(await engine.restoreSession() == nil)
        #expect(!engine.isSessionLoaded)
        try await makeSessionReadable(database)
        await app.retryLoad()
        #expect(engine.isSessionLoaded)
        #expect(engine.store.tabs[kept] != nil)
    }

    @Test func aSaveWhoseTimeRanOutStopsWaitingForASlowWrite() async throws {
        let database = try AppDatabase.inMemory()
        let app = AppTabs(database: { database })
        let window = app.claim(saved: nil)
        await app.load()
        #expect(app.isLoaded)
        // Another write holds the database until `release` (a slow disk).
        let release = DispatchSemaphore(value: 0)
        await withCheckedContinuation { (arrived: CheckedContinuation<Void, Never>) in
            Task.detached {
                _ = try? await database.writer.write { _ in
                    arrived.resume()
                    release.wait()
                }
            }
        }
        let tab = app.store.open(URL(string: "https://example.com/slow"), in: window)
        let ended = Flag()
        let save = Task {
            await app.flush()
            ended.isSet = true
        }
        for _ in 0..<1_000 { await Task.yield() }
        #expect(!ended.isSet, "the save waits for the write while there is time")
        // The system's background time ran out (`BrowserSession.saveTabs` cancels its save).
        save.cancel()
        for _ in 0..<10_000 where !ended.isSet { await Task.yield() }
        #expect(ended.isSet, "the save stops waiting")
        release.signal()
        // The write still goes.
        await app.store.flush()
        let saved = try await database.loadTabSession()
        #expect(saved.tabs.map(\.id) == [tab])
    }

    @Test func leavingWhileThePrivateReadIsGoingWritesOnceItIsIn() async throws {
        let database = try AppDatabase.inMemory()
        let gate = Gate()
        let keeper = PrivateTabsKeeper(database: {
            await gate.hold()
            return database
        })
        let opened = SavedPrivateTab(
            id: UUID(), url: URL(string: "https://example.com/private")!, title: "Private",
            createdAt: Date(timeIntervalSince1970: 1), lastActiveAt: Date(timeIntervalSince1970: 2), interactionState: nil
        )
        let window = SavedPrivateWindow(id: UUID(), tabs: [opened])
        keeper.snapshot = { _ in [window] }
        keeper.load()
        await gate.waitForArrival()
        // A private tab was opened during launch and the app leaves while the file is being read.
        let save = Task { await keeper.saveNow() }
        for _ in 0..<10_000 where !keeper.isSaveWaitingForRead { await Task.yield() }
        #expect(keeper.isSaveWaitingForRead)
        await gate.open()
        await save.value
        guard case .windows(let saved) = await database.privateTabs.read() else {
            Issue.record("the private tabs file was not read back")
            return
        }
        #expect(saved.flatMap(\.tabs).map(\.id) == [opened.id])
    }

    @Test func aPrivateSaveWhoseTimeRanOutStopsWaitingForTheRead() async throws {
        let database = try AppDatabase.inMemory()
        let gate = Gate()
        let keeper = PrivateTabsKeeper(database: {
            await gate.hold()
            return database
        })
        keeper.load()
        await gate.waitForArrival()
        // Leaving three times while the read never ends: each save stops when its time runs out,
        // and none is left waiting.
        for _ in 0..<3 {
            let ended = Flag()
            let save = Task {
                await keeper.saveNow()
                ended.isSet = true
            }
            for _ in 0..<10_000 where !keeper.isSaveWaitingForRead { await Task.yield() }
            #expect(keeper.isSaveWaitingForRead)
            save.cancel()
            for _ in 0..<10_000 where !ended.isSet { await Task.yield() }
            #expect(ended.isSet)
            #expect(!keeper.isSaveWaitingForRead)
        }
        await gate.open()
        await keeper.reading?.value
    }

    /// A row the session read can't decode: the read fails, the saved session is still there.
    private func makeSessionUnreadable(_ database: AppDatabase) async throws {
        try await database.writer.write { db in
            try db.execute(sql: #"INSERT INTO "\#(Schema.profile)" (id, name, position) VALUES ('unreadable', 'X', 99)"#)
        }
        await #expect(throws: (any Error).self) { try await database.loadTabSession() }
    }

    /// The read works again (the row it could not decode is gone).
    private func makeSessionReadable(_ database: AppDatabase) async throws {
        try await database.writer.write { db in
            try db.execute(sql: #"DELETE FROM "\#(Schema.profile)" WHERE id = 'unreadable'"#)
        }
        _ = try await database.loadTabSession()
    }

    /// A session saved by an earlier launch, with one tab.
    private func savedTab(in database: AppDatabase) async throws -> TabID {
        let earlier = AppTabs(database: { database })
        let window = earlier.claim(saved: nil)
        await earlier.load()
        let tab = earlier.store.open(URL(string: "https://example.com/saved"), in: window)
        await earlier.flush()
        let saved = try await database.loadTabSession()
        try #require(saved.tabs.map(\.id) == [tab])
        return tab
    }
}

@MainActor private final class Flag {
    var isSet = false
}

/// Holds `hold()` until `open()`; `waitForArrival()` returns once something is held.
private actor Gate {
    private var isOpen = false
    private var held: [CheckedContinuation<Void, Never>] = []
    private var arrivals: [CheckedContinuation<Void, Never>] = []

    func hold() async {
        if isOpen { return }
        for arrival in arrivals { arrival.resume() }
        arrivals = []
        await withCheckedContinuation { held.append($0) }
    }

    func waitForArrival() async {
        if !held.isEmpty { return }
        await withCheckedContinuation { arrivals.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in held { waiter.resume() }
        held = []
    }
}
#endif
