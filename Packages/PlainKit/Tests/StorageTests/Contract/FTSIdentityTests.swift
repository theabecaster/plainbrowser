import BrowserCore
import Foundation
import PlainSQLite
@testable import Storage
import Testing

/// Every full-text index in its own identity (`grdb-removal.md`, step 2, "FTS integrity"):
/// `historySearch` and `readingListSearch` keyed by an integer primary key, `tabSearch` by the
/// hidden rowid of a UUID-keyed table, `historyRanked` and `historyLead` by `searchOrder`. After an
/// insert, an update and a delete, MATCH finds the row under that key (and the old text no more),
/// and FTS5's `integrity-check` with `rank = 1` compares the index with its external content. The
/// mid-move state (the first index still there, the ordered one partial) is its own case.
@Suite(.serialized) struct FTSIdentityTests {
    static func rowIDs(_ index: String, _ query: String, in db: Database) throws -> [Int64] {
        try Int64.fetchAll(db, sql: "SELECT rowid FROM \(index) WHERE \(index) MATCH ? ORDER BY rowid", arguments: [query])
    }

    static func integrity(_ db: Database, _ indexes: [String]) throws {
        for index in indexes {
            try db.execute(sql: "INSERT INTO \(index)(\(index), rank) VALUES ('integrity-check', 1)")
        }
    }

    static let date = FixtureContent.date(0)

    /// History pages: the ordered indexes by `searchOrder`, and the first index (when present)
    /// by the page's id.
    static func checkHistory(_ database: AppDatabase, firstIndex: Bool) async throws {
        let url = URL(string: "https://zebrafish.example/stripes")!
        try await database.apply([.visit(HistoryVisit(url: url, title: "Quokka diary", visitedAt: date))])
        let key = { @Sendable (db: Database) in
            try Row.fetchOne(db, sql: "SELECT id, searchOrder FROM historyPlace WHERE url = ?", arguments: [url.absoluteString])!
        }
        try await database.writer.write { db throws in
            let row = try key(db)
            let id: Int64 = row["id"], order: Int64 = row["searchOrder"]
            #expect(try rowIDs("historyRanked", "quokka", in: db) == [order])
            #expect(try rowIDs("historyLead", "zebrafish", in: db) == [order])
            if firstIndex { #expect(try rowIDs("historySearch", "quokka", in: db) == [id]) }
        }
        try await database.apply([.title("Wombat notes", url: url)])
        try await database.writer.write { db throws in
            let row = try key(db)
            let id: Int64 = row["id"], order: Int64 = row["searchOrder"]
            #expect(try rowIDs("historyRanked", "quokka", in: db).isEmpty)
            #expect(try rowIDs("historyRanked", "wombat", in: db) == [order])
            #expect(try rowIDs("historyLead", "zebrafish", in: db) == [order], "a title change keeps the lead")
            if firstIndex {
                #expect(try rowIDs("historySearch", "quokka", in: db).isEmpty)
                #expect(try rowIDs("historySearch", "wombat", in: db) == [id])
            }
        }
        // The address (so the lead) and the frecency change: the page moves to a new
        // `searchOrder`, and every index follows it there, under the new text only.
        let oldOrder = try await database.writer.read { db throws in try key(db)["searchOrder"] as Int64 }
        try await database.writer.write { db throws in
            try db.execute(
                sql: "UPDATE historyPlace SET address = 'yakfarm.example/stripes', frecency = frecency + 1000 WHERE url = ?",
                arguments: [url.absoluteString])
            let row = try key(db)
            let id: Int64 = row["id"], order: Int64 = row["searchOrder"]
            #expect(order != oldOrder, "the frecency moved the page")
            #expect(try rowIDs("historyLead", "zebrafish", in: db).isEmpty)
            #expect(try rowIDs("historyLead", "yakfarm", in: db) == [order])
            #expect(try rowIDs("historyRanked", "address : zebrafish", in: db).isEmpty)
            #expect(try rowIDs("historyRanked", "address : yakfarm", in: db) == [order])
            #expect(try rowIDs("historyRanked", "wombat", in: db) == [order])
            if firstIndex {
                #expect(try rowIDs("historySearch", "zebrafish", in: db).isEmpty)
                #expect(try rowIDs("historySearch", "yakfarm", in: db) == [id])
                #expect(try rowIDs("historySearch", "wombat", in: db) == [id])
            } else {
                try integrity(db, ["historyRanked", "historyLead"])
            }
        }
        try await database.deleteHistory(for: url)
        let left = try await database.writer.read { db throws in
            try rowIDs("historyRanked", "wombat", in: db) + rowIDs("historyLead", "yakfarm", in: db)
                + rowIDs("historyRanked", "yakfarm", in: db)
                + (firstIndex ? rowIDs("historySearch", "wombat", in: db) + rowIDs("historySearch", "yakfarm", in: db) : [])
        }
        #expect(left.isEmpty)
    }

    /// Archived tabs: `tabSearch` by the tab table's hidden rowid (its key is a UUID).
    static func checkTabs(_ database: AppDatabase) async throws {
        let id = Fixed.id(0xF75)
        database.tabSession.enqueue(.archive([TabEntry(id: id, url: URL(string: "https://okapi.example/")!, title: "Okapi tab", createdAt: date)], at: date))
        await database.tabSession.flush()
        let rowID = { @Sendable (db: Database) in try Int64.fetchOne(db, sql: "SELECT rowid FROM tab WHERE id = ?", arguments: [id.uuidString])! }
        try await database.writer.write { db throws in
            #expect(try rowIDs("tabSearch", "okapi", in: db) == [try rowID(db)])
            try db.execute(sql: "UPDATE tab SET title = 'Narwhal tab' WHERE id = ?", arguments: [id.uuidString])
            #expect(try rowIDs("tabSearch", "title : okapi", in: db).isEmpty)
            #expect(try rowIDs("tabSearch", "narwhal", in: db) == [try rowID(db)])
        }
        database.tabSession.enqueue(.deleteArchived([id]))
        await database.tabSession.flush()
        try await database.writer.write { db throws in
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM tab WHERE id = ?", arguments: [id.uuidString]) == 0)
            #expect(try rowIDs("tabSearch", "narwhal", in: db).isEmpty)
        }
    }

    /// The reading list: `readingListSearch` by the item's id.
    static func checkReadingList(_ database: AppDatabase) async throws {
        let url = URL(string: "https://axolotl.example/")!
        let item = try await database.saveForLater(SavedPage(url: url, title: "Capybara read"), at: date)
        let id = try #require(item.id)
        try await database.writer.read { db throws in #expect(try rowIDs("readingListSearch", "capybara", in: db) == [id]) }
        try await database.saveForLater(SavedPage(url: url, title: "Pangolin read"), at: date)
        try await database.writer.read { db throws in
            #expect(try rowIDs("readingListSearch", "capybara", in: db).isEmpty)
            #expect(try rowIDs("readingListSearch", "pangolin", in: db) == [id])
            #expect(try rowIDs("readingListSearch", "axolotl", in: db) == [id])
        }
        try await database.removeReadingListItem(id: id)
        try await database.writer.read { db throws in #expect(try rowIDs("readingListSearch", "pangolin", in: db).isEmpty) }
    }

    @Test func everyIndexInItsOwnIdentity() async throws {
        let folder = try TemporaryFolder("plain-fts-identity")
        let database = try await AppDatabase.openWithoutBackgroundWork(at: folder.url.appending(path: "Plain.sqlite"))
        try await FixtureContent.write(into: database)
        try await Self.checkHistory(database, firstIndex: false)
        try await Self.checkTabs(database)
        try await Self.checkReadingList(database)
        try await database.writer.write { db throws in
            #expect(try !db.tableExists("historySearch"))
            try Self.integrity(db, ["historyRanked", "historyLead", "tabSearch", "readingListSearch"])
        }
    }

    /// The GRDB-written mid-move fixture: `historySearch` answers by page id while the ordered
    /// indexes are partial (their integrity is checked only once the move ends).
    @Test func midMoveEveryIndexInItsOwnIdentity() async throws {
        let folder = try TemporaryFolder("plain-fts-mid-move")
        let path = folder.url.appending(path: "Plain.sqlite")
        try FileManager.default.copyItem(at: Goldens.bundled("Fixtures", "v12-mid-move.sqlite"), to: path)
        let database = try await AppDatabase.openWithoutBackgroundWork(at: path, tabStateDirectory: folder.url.appending(path: "TabState"))
        #expect(database.historyIndex.isMoving)
        try await Self.checkHistory(database, firstIndex: true)
        try await Self.checkTabs(database)
        try await Self.checkReadingList(database)
        try await database.writer.write { db throws in try Self.integrity(db, ["historySearch", "tabSearch", "readingListSearch"]) }
        try await database.moveHistoryIntoOrderedIndex()
        #expect(!database.historyIndex.isMoving)
        try await Self.checkHistory(database, firstIndex: false)
        try await database.writer.write { db throws in
            try Self.integrity(db, ["historyRanked", "historyLead", "tabSearch", "readingListSearch"])
        }
    }
}

/// A temporary folder removed when the value goes.
final class TemporaryFolder: Sendable {
    let url: URL

    init(_ prefix: String) throws {
        url = FileManager.default.temporaryDirectory.appending(path: "\(prefix)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}
