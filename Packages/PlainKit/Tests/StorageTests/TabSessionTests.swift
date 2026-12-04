import BrowserCore
import Foundation
import GRDB
import PlainSQLite
@testable import Storage
import Synchronization
import Testing

@MainActor
@Suite struct TabSessionTests {
    func url(_ name: String) -> URL { URL(string: "https://\(name).example/")! }

    func makeStore(_ database: AppDatabase, clock: @escaping @Sendable () -> Date = { t0 }) async throws -> TabStore {
        TabStore(session: try await database.loadTabSession(), persistence: database.tabSession, now: clock)
    }

    @Test func sessionRoundTripsThroughTheDatabase() async throws {
        let database = try AppDatabase.inMemory()
        let store = try await makeStore(database)
        let window = store.windows[0].id
        let a = store.open(url("a"), title: "A")
        let b = store.open(url("b"), inBackground: true)
        store.setPinned(true, for: b)
        let child = store.open(url("c"), opener: a, inBackground: true)
        let closed = store.open(url("closed"), inBackground: true)
        store.close(closed)
        store.open(url("private"), isPrivate: true)
        store.split(window, showing: child)
        store.updatePage(a, url: url("a2"), title: "A2")
        store.setThumbnail(TabThumbnail(fileName: "x.jpg", revision: 3), for: a)
        let second = store.addWindow()
        store.open(url("w2"), in: second)
        await store.flush()

        let restored = TabStore(session: try await database.loadTabSession())
        #expect(restored.session == store.session)
        #expect(restored.windows[0].tabIDs == [b, a, child])
        #expect(restored.windows[0].privateTabIDs.isEmpty, "private tabs are never written")
        #expect(restored.windows[0].panes == [child], "a private and a regular page never share the screen")
        #expect(restored.tabs[a]?.thumbnail == TabThumbnail(fileName: "x.jpg", revision: 3))
        #expect(restored.tabs[child]?.openerID == a)
        #expect(restored.recentlyClosed.map { $0.tabs.map(\.entry.id) } == [[closed]])
        #expect(restored.reopenLastClosed() == [closed])
        #expect(restored.windows[0].tabIDs == [b, a, child, closed])
    }

    /// Splits are list entries with their id and focus (docs/research/tab-model-2026-11-30.md,
    /// section 4): one on screen with an empty half and one parked come back as the same entries.
    @Test func splitEntriesRoundTripThroughTheDatabase() async throws {
        let database = try AppDatabase.inMemory()
        let store = try await makeStore(database)
        let window = store.windows[0].id
        let a = store.open(url("a")), b = store.open(url("b")), c = store.open(url("c"))
        store.select(a)
        store.split(window, showing: b)
        store.focusPane(0, in: window)
        store.select(c)
        store.split(window, showing: nil)
        let empty = try #require(store.windows[0].panes[1])
        await store.flush()

        let restored = try await makeStore(database)
        #expect(restored.entries(in: window) == store.entries(in: window))
        #expect(restored.entries(in: window).map(\.tabIDs) == [[a, b], [c, empty]])
        #expect(restored.windows[0].splits.first { $0.tabs == [a, b] }?.focused == 0, "the parked split keeps its focus")
        #expect(restored.windows[0].panes == [c, empty])
        #expect(restored.emptyHalfTabIDs == [empty])
    }

    /// A closed split's own focused half is written with it: reopened after a relaunch, a parked
    /// split comes back focused on that half, not the left one.
    @Test func aClosedSplitsFocusRoundTripsThroughTheDatabase() async throws {
        let database = try AppDatabase.inMemory()
        let store = try await makeStore(database)
        let window = store.windows[0].id
        let a = store.open(url("a")), b = store.open(url("b")), c = store.open(url("c"))
        store.select(a)
        store.split(window, showing: b)
        store.select(c)
        store.closeAllTabs(in: window)
        await store.flush()

        let restored = try await makeStore(database)
        let closed = try #require(restored.recentlyClosed.last)
        #expect(closed.tabs.first { $0.entry.id == b }?.splitFocused == true)
        #expect(closed.tabs.first { $0.entry.id == a }?.splitFocused == false)
        restored.reopenLastClosed()
        #expect(restored.windows[0].splits.first { $0.tabs == [a, b] }?.focused == 1)
    }

    @Test func laterChangesUpdateAndRemoveRows() async throws {
        let database = try AppDatabase.inMemory()
        let store = try await makeStore(database)
        let window = store.windows[0].id
        let a = store.open(url("a")), b = store.open(url("b")), c = store.open(url("c"))
        await store.flush()
        store.move(c, to: 0)
        store.close(b)
        store.closeAllTabs(in: window)
        await store.flush()
        var loaded = try await database.loadTabSession()
        #expect(loaded.tabs.isEmpty)
        #expect(loaded.recentlyClosed.count == 2)

        // Reopening pops the newest batch: Close All's [c, a].
        let restored = TabStore(session: loaded, persistence: database.tabSession)
        #expect(restored.reopenLastClosed() == [c, a])
        restored.clearRecentlyClosed()
        await restored.flush()
        loaded = try await database.loadTabSession()
        #expect(loaded.windows[0].tabIDs == [c, a])
        #expect(loaded.recentlyClosed.isEmpty)
    }

    @Test func manyQuickChangesAreOneConsistentWrite() async throws {
        let database = try AppDatabase.inMemory()
        let store = try await makeStore(database)
        var ids: [TabID] = []
        for index in 0 ..< 50 { ids.append(store.open(url("t\(index)"))) }
        for (index, id) in ids.enumerated() { store.updatePage(id, url: url("t\(index)"), title: "Title \(index)") }
        await store.flush()
        let loaded = try await database.loadTabSession()
        #expect(loaded.windows[0].tabIDs == ids)
        #expect(Set(loaded.tabs.map(\.title)) == Set((0 ..< 50).map { "Title \($0)" }))
        #expect(database.tabSession.lastError == nil)
    }

    @Test func aTitleChangeWritesOneRow() async throws {
        let database = try AppDatabase.inMemory()
        let store = try await makeStore(database)
        for index in 0 ..< 100 { store.open(url("t\(index)"), inBackground: true) }
        let first = store.windows[0].tabIDs[0]
        let before = store.session
        store.updatePage(first, url: url("new"), title: "New")
        let after = store.session
        let (full, diff) = try await database.writer.write { db in
            var start = db.totalChangesCount
            _ = try TabSessionWriter.apply([.session(before)], written: nil, archiveLimit: 10, in: db)
            let full = db.totalChangesCount - start
            start = db.totalChangesCount
            _ = try TabSessionWriter.apply([.session(after)], written: before, archiveLimit: 10, in: db)
            return (full, db.totalChangesCount - start)
        }
        // One row, plus the full-text index triggers that follow it, against 100 rows and more.
        #expect(full >= 100)
        #expect(diff > 0 && diff < 10)
    }

    // MARK: Archive

    @Test func archivedTabsAreSearchableAndRestorable() async throws {
        let database = try AppDatabase.inMemory()
        let clock = TestDate()
        let store = try await makeStore(database, clock: { clock.now })
        let soup = store.open(URL(string: "https://recipes.example/soup")!, title: "Tomato soup at the Café", inBackground: true)
        let news = store.open(url("news"), title: "Morning news", inBackground: true)
        let open = store.open(url("open"), title: "Open soup")
        clock.advance(2 * 86_400)
        store.select(open)
        #expect(Set(await store.archiveIdleTabs(after: .oneDay)) == [soup, news])

        #expect(try await database.archivedTabCount() == 2)
        #expect(try await database.searchArchivedTabs("cafe").map(\.id) == [soup], "diacritics ignored")
        #expect(try await database.searchArchivedTabs("tom so").map(\.id) == [soup], "word prefixes")
        #expect(try await database.searchArchivedTabs("recipes.ex").map(\.id) == [soup], "address")
        #expect(try await database.searchArchivedTabs("soup").map(\.id) == [soup], "open tabs are not in the archive")
        #expect(try await database.searchArchivedTabs("caf\" OR \"news").isEmpty, "typed syntax is text, not FTS operators")
        #expect(Set(try await database.searchArchivedTabs("  ").map(\.id)) == [soup, news])
        let found = try #require(try await database.archivedTabs().first { $0.id == soup })
        #expect(found.archivedAt == clock.now)
        #expect(found.entry.title == "Tomato soup at the Café")

        store.restoreArchived(found.entry)
        #expect(try await database.archivedTabs().map(\.id) == [news])
        let loaded = try await database.loadTabSession()
        #expect(loaded.windows[0].tabIDs == [open, soup])
    }

    @Test func archiveOverTheCapDropsTheOldestWithTheirStateFiles() async throws {
        let database = try AppDatabase.inMemory()
        defer { try? FileManager.default.removeItem(at: database.tabStates.directory) }
        let writer = TabSessionWriter(writers: database.writers, tabStates: database.tabStates, delay: .zero, archiveLimit: 2)
        let entries = (0 ..< 3).map { TabEntry(url: url("t\($0)"), createdAt: t0) }
        for entry in entries { try await database.tabStates.write(Data([1]), for: entry.id) }
        for (index, entry) in entries.enumerated() {
            writer.enqueue(.archive([entry], at: t0.addingTimeInterval(Double(index))))
        }
        await writer.flush()
        #expect(try await database.archivedTabs().map(\.id) == [entries[2].id, entries[1].id])
        #expect(try await database.tabStates.read(for: entries[0].id) == nil)
        #expect(try await database.tabStates.read(for: entries[1].id) != nil)
    }

    @Test func deletingArchivedTabsRemovesRowsAndStateFiles() async throws {
        let database = try AppDatabase.inMemory()
        defer { try? FileManager.default.removeItem(at: database.tabStates.directory) }
        let store = try await makeStore(database)
        let entries = (0 ..< 3).map { TabEntry(url: url("t\($0)"), createdAt: t0) }
        for entry in entries { try await database.tabStates.write(Data([1]), for: entry.id) }
        database.tabSession.enqueue(.archive(entries, at: t0))
        store.deleteArchived([entries[0].id])
        #expect(try await database.archivedTabCount() == 2)
        #expect(try await database.tabStates.read(for: entries[0].id) == nil)
        store.clearArchive()
        #expect(try await database.archivedTabCount() == 0)
        #expect(try await database.tabStates.read(for: entries[2].id) == nil)
    }

    @Test func archivedTabsLeaveAfter30DaysWithTheirStateFilesAndStayInHistory() async throws {
        let database = try AppDatabase.inMemory()
        defer { try? FileManager.default.removeItem(at: database.tabStates.directory) }
        let clock = TestDate()
        let store = try await makeStore(database, clock: { clock.now })
        let old = TabEntry(url: url("old"), title: "Old", createdAt: t0)
        let kept = TabEntry(url: url("kept"), title: "Kept", createdAt: t0)
        for entry in [old, kept] { try await database.tabStates.write(Data([1]), for: entry.id) }
        try await database.apply([.visit(HistoryVisit(url: url("old"), title: "Old", visitedAt: t0))])
        let lifetime = FixedChoices.archivedTabLifetime
        database.tabSession.enqueue(.archive([old], at: t0))
        database.tabSession.enqueue(.archive([kept], at: t0.addingTimeInterval(2 * 86_400)))

        // A minute short of 30 days: nothing goes.
        clock.advance(lifetime - 60)
        store.pruneArchive()
        #expect(try await database.archivedTabCount() == 2)

        clock.advance(120)
        store.pruneArchive()
        #expect(try await database.archivedTabs().map(\.id) == [kept.id])
        #expect(try await database.tabStates.read(for: old.id) == nil, "its state file goes with it")
        #expect(try await database.tabStates.read(for: kept.id) != nil)
        #expect(try await database.recentVisits(limit: 10).map(\.url) == [url("old")], "History keeps the page")
    }

    @Test func pruningClearsEveryProfilesExpiredTabsOnly() async throws {
        let database = try AppDatabase.inMemory()
        let clock = TestDate()
        let store = try await makeStore(database, clock: { clock.now })
        let work = try #require(store.addProfile(named: "Work"))
        let personalOld = TabEntry(url: url("p-old"), createdAt: t0)
        let workOld = TabEntry(url: url("w-old"), profileID: work, createdAt: t0)
        let workNew = TabEntry(url: url("w-new"), profileID: work, createdAt: t0)
        database.tabSession.enqueue(.archive([personalOld, workOld], at: t0))
        database.tabSession.enqueue(.archive([workNew], at: t0.addingTimeInterval(10 * 86_400)))
        clock.advance(FixedChoices.archivedTabLifetime + 1)
        store.pruneArchive()
        #expect(try await database.archivedTabCount(profile: Profile.defaultID) == 0)
        #expect(try await database.archivedTabs(profile: work).map(\.id) == [workNew.id])
    }

    // MARK: State files

    @Test func closedTabsKeepStateFilesUntilTheyLeaveTheStack() async throws {
        let database = try AppDatabase.inMemory()
        defer { try? FileManager.default.removeItem(at: database.tabStates.directory) }
        let store = try await makeStore(database)
        let first = store.open(url("first"))
        await store.flush()
        try await database.tabStates.write(Data([1]), for: first)
        store.close(first)
        await store.flush()
        #expect(try await database.tabStates.read(for: first) != nil, "Reopen Closed Tab still needs it")
        try await database.removeOrphanedTabStates()
        #expect(try await database.tabStates.read(for: first) != nil)
        #expect(try await database.referencedTabIDs().contains(first))

        for index in 0 ..< FixedChoices.recentlyClosedLimit { store.close(store.open(url("t\(index)"))) }
        await store.flush()
        #expect(try await database.tabStates.read(for: first) == nil)
        #expect(try await !database.referencedTabIDs().contains(first))
    }

    @Test func aRestoredTabClosedBeforeTheWriteLeavesTheArchive() async throws {
        let database = try AppDatabase.inMemory()
        let store = try await makeStore(database)
        let entry = TabEntry(url: url("old"), createdAt: t0)
        database.tabSession.enqueue(.archive([entry], at: t0))
        await database.tabSession.flush()
        store.restoreArchived(entry)
        store.close(entry.id)
        await store.flush()
        #expect(try await database.archivedTabCount() == 0)
        #expect(try await database.loadTabSession().recentlyClosed.first?.tabs.first?.entry.id == entry.id)

        // Even when nothing about it is left in the session.
        let other = TabEntry(url: url("other"), createdAt: t0)
        database.tabSession.enqueue(.archive([other], at: t0))
        await database.tabSession.flush()
        store.restoreArchived(other)
        store.close(other.id)
        store.clearRecentlyClosed()
        await store.flush()
        #expect(try await database.archivedTabCount() == 0)
    }

    @Test func aRetriedBatchLandsBeforeTheBatchesBehindIt() async throws {
        let database = try AppDatabase.inMemory()
        let calls = Mutex(0)
        try await database.writer.write { db in
            db.add(function: PlainSQLite.DatabaseFunction("plainFailOnce", argumentCount: 0) { _ in
                let first = calls.withLock { count in
                    count += 1
                    return count == 1
                }
                if first { throw PlainSQLite.DatabaseError(message: "injected failure") }
                return nil
            })
            try db.execute(sql: "CREATE TEMP TRIGGER failOnce BEFORE INSERT ON tabWindow BEGIN SELECT plainFailOnce(); END")
        }
        let writer = TabSessionWriter(writers: database.writers, tabStates: database.tabStates, delay: .seconds(60))
        let window = WindowID()
        let a = TabEntry(title: "first", createdAt: t0)
        writer.enqueue(.session(TabSession(windows: [WindowSession(id: window, tabIDs: [a.id], panes: [a.id], focusedPane: 0)], tabs: [a])))
        writer.startWrite() // the first batch is in the chain before the second is enqueued
        var b = a
        b.title = "second"
        writer.enqueue(.session(TabSession(windows: [WindowSession(id: window, tabIDs: [b.id], panes: [b.id], focusedPane: 0)], tabs: [b])))
        await writer.flush()
        #expect(try await database.loadTabSession().tabs.map(\.title) == ["second"])
    }

    @Test func aFailedWriteIsRetriedInOrder() async throws {
        let database = try AppDatabase.inMemory()
        let calls = Mutex(0)
        try await database.writer.write { db in
            db.add(function: PlainSQLite.DatabaseFunction("plainFailOnce", argumentCount: 0) { _ in
                let first = calls.withLock { count in
                    count += 1
                    return count == 1
                }
                if first { throw PlainSQLite.DatabaseError(message: "injected failure") }
                return nil
            })
            try db.execute(sql: "CREATE TEMP TRIGGER failOnce BEFORE INSERT ON tabWindow BEGIN SELECT plainFailOnce(); END")
        }
        let store = try await makeStore(database)
        let archived = TabEntry(url: url("archived"), createdAt: t0)
        database.tabSession.enqueue(.archive([archived], at: t0))
        let a = store.open(url("a"))
        await store.flush()
        #expect(database.tabSession.lastError != nil)
        #expect(try await database.archivedTabs().map(\.id) == [archived.id])
        #expect(try await database.loadTabSession().windows.first?.tabIDs == [a])
    }

    @Test func aTabFromBeforeWindowsClosedBeforeTheFirstSaveIsDeleted() async throws {
        let database = try AppDatabase.inMemory()
        let ids = [UUID(), UUID()]
        try await database.writer.write { db in
            for (position, id) in ids.enumerated() {
                try TabRecord(id: id, url: URL(string: "https://old\(position).example/"), title: nil, position: position, lastActiveAt: t0)
                    .insert(db)
            }
        }
        let store = try await makeStore(database)
        store.close(ids[0])
        await store.flush()
        let loaded = try await database.loadTabSession()
        #expect(loaded.windows.first?.tabIDs == [ids[1]])
        #expect(loaded.tabs.map(\.id) == [ids[1]])
    }

    // MARK: Migration

    @Test func tabsSavedBeforeWindowsLoadIntoTheFirstWindowInOrder() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.grdbMigrator.migrate(queue, upTo: "v3.siteIndex")
        let ids = [UUID(), UUID()]
        try queue.write { db in
            for (position, id) in ids.enumerated().reversed() {
                try db.execute(
                    sql: "INSERT INTO tab (id, url, title, position, lastActiveAt, isArchived) VALUES (?, ?, ?, ?, ?, 0)",
                    arguments: [id.uuidString, "https://old\(position).example/", "Old \(position)", position, t0]
                )
            }
        }
        try AppDatabase.grdbMigrator.migrate(queue)
        let session = try queue.read { db in try AppDatabase.readTabSession(db.plain) }
        #expect(session.windows.isEmpty)
        let store = TabStore(session: session)
        #expect(store.windows[0].tabIDs == ids)
        #expect(store.tabs[ids[1]]?.createdAt == t0)
        #expect(store.tabs[ids[1]]?.title == "Old 1")
    }
}

/// A date the test moves by hand.
final class TestDate: @unchecked Sendable {
    private let lock = NSLock()
    private var date = t0
    var now: Date { lock.withLock { date } }
    func advance(_ seconds: TimeInterval) { lock.withLock { date += seconds } }
}
