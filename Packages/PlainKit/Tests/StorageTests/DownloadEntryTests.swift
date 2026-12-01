import Foundation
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
}
