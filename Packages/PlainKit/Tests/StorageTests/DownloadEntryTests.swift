import Foundation
import PlainSQLite
@testable import Storage
import Testing

/// The kept Downloads list: rows round-trip, oldest first; deleting by id and clearing.
@Suite struct DownloadEntryTests {
    @Test func rowsRoundTripOldestFirstAndGo() async throws {
        let database = try AppDatabase.inMemory()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let first = DownloadEntry(
            id: UUID(), fileName: "notes.txt", sourceURL: URL(string: "https://example.com/notes.txt"), bytes: 5,
            finishedAt: now.addingTimeInterval(-60)
        )
        let second = DownloadEntry(id: UUID(), fileName: "a b 2.zip", sourceURL: nil, bytes: 4096, finishedAt: now)
        try await database.saveDownload(second)
        try await database.saveDownload(first)
        // Saving again replaces, never duplicates.
        try await database.saveDownload(first)
        #expect(try await database.downloadEntries() == [first, second])

        try await database.deleteDownloads(ids: [first.id])
        #expect(try await database.downloadEntries() == [second])

        try await database.clearDownloads()
        #expect(try await database.downloadEntries().isEmpty)
    }

    /// D1: a row keeps its file's number, every bit of it (SQLite's integer is signed).
    @Test func theFileNumberRoundTrips() async throws {
        let database = try AppDatabase.inMemory()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let small = DownloadEntry(id: UUID(), fileName: "a.pdf", sourceURL: nil, bytes: 1, finishedAt: now, fileNumber: 42)
        let large = DownloadEntry(
            id: UUID(), fileName: "b.pdf", sourceURL: nil, bytes: 1, finishedAt: now.addingTimeInterval(1), fileNumber: .max)
        let unknown = DownloadEntry(id: UUID(), fileName: "c.pdf", sourceURL: nil, bytes: 1, finishedAt: now.addingTimeInterval(2))
        for entry in [small, large, unknown] { try await database.saveDownload(entry) }
        let read = try await database.downloadEntries()
        #expect(read == [small, large, unknown])
        #expect(read.map(\.fileNumber) == [42, .max, nil])
    }

    /// D1: `v19.downloadFileNumber` on a store an earlier build kept rows in. The rows stay as
    /// they were, with no number (unknown identity), and running the migrator again changes
    /// nothing.
    @Test func anUpgradedStoreKeepsItsRowsWithNoNumber() async throws {
        let migration = try SteppedMigration(upTo: "v18.syncExcludedRelease")
        try await migration.writer.write { db in
            try db.execute(sql: """
                INSERT INTO downloadEntry (id, fileName, sourceURL, bytes, finishedAt)
                VALUES ('00000000-0000-4000-8000-000000000500', 'report.pdf', 'https://a.example/report.pdf', 7, '2026-11-01 10:00:00.000')
                """)
        }
        try migration.finish()
        try migration.finish()
        let rows = try await migration.writer.read { db in
            try DownloadEntry.fetchAll(db, sql: "SELECT \(DownloadEntry.table.projection) FROM downloadEntry")
        }
        #expect(rows.count == 1)
        #expect(rows.first?.fileName == "report.pdf")
        #expect(rows.first?.bytes == 7)
        #expect(rows.first?.sourceURL == URL(string: "https://a.example/report.pdf"))
        #expect(rows.first?.fileNumber == nil, "an old row's identity is unknown")
    }
}
