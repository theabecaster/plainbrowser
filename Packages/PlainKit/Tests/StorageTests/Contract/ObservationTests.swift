import Foundation
@testable import Storage
import Testing

/// The two observations, with controlled barriers (a write, then await the value), never as raw
/// emission transcripts: coalescing is allowed.
@Suite struct ObservationTests {
    @Test func favoritesChangesDeliversTheInitialValueThenEachWrite() async throws {
        let database = try AppDatabase.inMemory()
        var iterator = database.favoritesChanges().makeAsyncIterator()
        #expect(await iterator.next()?.isEmpty == true)
        try await database.addFavorite(url: URL(string: "https://a.example/")!, title: "A")
        var value = await iterator.next()
        while value?.count != 1 { value = await iterator.next() }
        try await database.writer.write { db in try db.execute(sql: "DELETE FROM favorite") }
        value = await iterator.next()
        while value?.isEmpty != true { value = await iterator.next() }
        #expect(value?.isEmpty == true)
    }

    @Test func syncOutboxChangesReportsNonEmptyCounts() async throws {
        let database = try AppDatabase.inMemory()
        try await database.startSyncTracking()
        var iterator = database.syncOutboxChanges().makeAsyncIterator()
        try await database.addFavorite(url: URL(string: "https://a.example/")!, title: "A")
        var count = await iterator.next()
        while count != 2 { count = await iterator.next() }
        #expect(count == 2) // the favorite and the favorites' order
    }
}
