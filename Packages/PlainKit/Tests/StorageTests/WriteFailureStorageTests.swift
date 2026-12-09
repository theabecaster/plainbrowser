import BrowserCore
import Foundation
import PlainSQLite
@testable import Storage
import Testing

/// A batch that fails to write (a full disk, an I/O error, a lock held past its wait) rolls back
/// whole. The history and tab writers keep it and write it with the next change, instead of
/// dropping it.
@Suite struct WriteFailureStorageTests {
    /// Every insert into `table` fails until `heal`, as SQLite would fail it.
    private func failInserts(on table: String, in database: AppDatabase) async throws {
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TEMP TRIGGER fail_\(table) BEFORE INSERT ON main.\(table) BEGIN SELECT RAISE(ABORT, 'injected write failure'); END")
        }
    }

    private func heal(_ table: String, in database: AppDatabase) async throws {
        try await database.writer.write { db in try db.execute(sql: "DROP TRIGGER temp.fail_\(table)") }
    }

    @Test func aHistoryBatchThatFailsIsWrittenWithTheNextOne() async throws {
        let database = try AppDatabase.inMemory()
        let recorder = HistoryRecorder(database: database, interval: .seconds(60), batchSize: 100)
        try await failInserts(on: Schema.historyVisit, in: database)
        await recorder.record(visit("https://first.example"))
        await recorder.flush()
        #expect(await recorder.lastError != nil)
        #expect(try await database.recentVisits(limit: 10).isEmpty)

        try await heal(Schema.historyVisit, in: database)
        await recorder.record(visit("https://second.example", at: 1))
        await recorder.flush()
        #expect(Set(try await database.recentVisits(limit: 10).compactMap(\.url.host)) == ["first.example", "second.example"])
    }

    @Test func aFailedHistoryBatchDoesNotComeBackAfterAClear() async throws {
        let database = try AppDatabase.inMemory()
        let recorder = HistoryRecorder(database: database, interval: .seconds(60), batchSize: 100)
        try await failInserts(on: Schema.historyVisit, in: database)
        await recorder.record(visit("https://first.example"))
        await recorder.flush()
        try await heal(Schema.historyVisit, in: database)
        try await recorder.clearHistory()
        await recorder.flush()
        #expect(try await database.recentVisits(limit: 10).isEmpty)
    }

    @Test func deletingOnePageKeepsTheOtherVisitsOfAFailedBatch() async throws {
        let database = try AppDatabase.inMemory()
        let recorder = HistoryRecorder(database: database, interval: .seconds(60), batchSize: 100)
        try await failInserts(on: Schema.historyVisit, in: database)
        await recorder.record(visit("https://gone.example/"))
        await recorder.record(visit("https://kept.example/", at: 1))
        await recorder.flush()
        try await heal(Schema.historyVisit, in: database)
        try await recorder.deleteHistory(for: URL(string: "https://gone.example/")!)
        await recorder.flush()
        #expect(try await database.recentVisits(limit: 10).compactMap(\.url.host) == ["kept.example"])
    }

    @Test func anArchiveThatFailsToWriteIsKeptForTheNextWrite() async throws {
        let database = try AppDatabase.inMemory()
        defer { try? FileManager.default.removeItem(at: database.tabStates.directory) }
        let writer = TabSessionWriter(writer: database.writer, tabStates: database.tabStates, delay: .zero)
        let entry = TabEntry(url: URL(string: "https://kept.example/")!, createdAt: t0)
        try await failInserts(on: Schema.tab, in: database)
        writer.enqueue(.archive([entry], at: t0))
        await writer.flush()
        #expect(writer.lastError != nil)
        #expect(try await database.archivedTabs().isEmpty)

        try await heal(Schema.tab, in: database)
        await writer.flush()
        #expect(try await database.archivedTabs().map(\.id) == [entry.id])
    }
}
