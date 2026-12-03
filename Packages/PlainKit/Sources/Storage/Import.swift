import BrowserCore
import Foundation
import GRDB

// Importing from another browser (docs/research/import.md): the writes. BrowserImport reads the
// files into these plain values; the writes merge them into a profile's database, never doubling
// what is already there.

/// A bookmark to add to the favorites.
public struct ImportedFavorite: Hashable, Sendable {
    public var url: URL
    public var title: String?

    public init(url: URL, title: String?) {
        self.url = url
        self.title = title
    }
}

/// A page to add to the reading list.
public struct ImportedReadingItem: Hashable, Sendable {
    public var url: URL
    public var title: String?
    public var addedAt: Date
    /// When it was opened in the other browser; nil keeps it unread.
    public var readAt: Date?

    public init(url: URL, title: String?, addedAt: Date, readAt: Date? = nil) {
        self.url = url
        self.title = title
        self.addedAt = addedAt
        self.readAt = readAt
    }
}

/// A page from another browser's history.
public struct ImportedPage: Hashable, Sendable {
    public var url: URL
    public var title: String?
    /// The visit's date; for a page with a `count`, its latest visit.
    public var date: Date
    /// How many visits the other browser counted (Safari's export): the page becomes one row that
    /// stands for them. Nil for one real visit (Chrome's Takeout lists each visit).
    public var count: Int?

    public init(url: URL, title: String?, date: Date, count: Int? = nil) {
        self.url = url
        self.title = title
        self.date = date
        self.count = count
    }
}

extension AppDatabase {
    /// Adds the favorites not already there, after the existing ones in the given order, at most
    /// `limit`. Returns how many were added. One write: favorites are a short list.
    public func importFavorites(
        _ favorites: [ImportedFavorite], limit: Int = FixedChoices.importMaxFavorites
    ) async throws -> Int {
        guard !favorites.isEmpty, limit > 0 else { return 0 }
        return try await writer.write { db in
            var known = Set(try String.fetchAll(db, sql: "SELECT url FROM \(Schema.favorite)").map(Self.favoriteKey))
            var next = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(position) + 1, 0) FROM \(Schema.favorite)") ?? 0
            var added = 0
            for item in favorites where added < limit {
                guard known.insert(Self.favoriteKey(item.url.absoluteString)).inserted else { continue }
                var favorite = Favorite(id: nil, url: item.url, title: item.title, position: next)
                try favorite.insert(db)
                next += 1
                added += 1
            }
            return added
        }
    }

    /// The address as favorites compare it: exact, except that an empty path is "/"
    /// ("https://a.com" and "https://a.com/" are one page).
    static func favoriteKey(_ address: String) -> String {
        guard var components = URLComponents(string: address), components.path.isEmpty, components.host != nil else {
            return address
        }
        components.path = "/"
        return components.string ?? address
    }

    /// Adds the pages not already in the reading list; a page already saved keeps its state and
    /// copy. Returns how many were added.
    public func importReadingList(_ items: [ImportedReadingItem]) async throws -> Int {
        guard !items.isEmpty else { return 0 }
        var added = 0
        for start in stride(from: 0, to: items.count, by: FixedChoices.importBatchSize) {
            try Task.checkCancellation()
            let batch = items[start..<min(items.count, start + FixedChoices.importBatchSize)]
            added += try await writer.write { db in
                var added = 0
                for item in batch {
                    guard try ReadingListItem.filter(Column("url") == item.url).fetchCount(db) == 0 else { continue }
                    var row = ReadingListItem(
                        id: nil, url: item.url, address: HistoryPlace.searchableAddress(item.url), title: item.title,
                        siteName: nil, excerpt: nil, addedAt: item.addedAt, readAt: item.readAt, copyLength: nil
                    )
                    try row.insert(db)
                    added += 1
                }
                return added
            }
        }
        return added
    }

    /// Merges `pages` into history, `FixedChoices.importBatchSize` at a time, each batch its own
    /// short write through the one history writer (`historyRecorder`), so page visits and the
    /// address bar never wait long. Returns how many pages were added or updated.
    ///
    /// Never doubles: a page with a `count` keeps one imported row per address, replaced only by
    /// a newer one (a later export); a single visit at the same address and moment as a stored one
    /// is skipped. Visits Plain recorded itself are never touched. A delete or clear of history
    /// while this runs stops it (`HistoryImportStopped`): what it wrote before is cleared with the
    /// rest, and nothing after is written. Cancelling stops it between batches.
    ///
    /// - Parameter progress: pages handled so far, after each batch.
    public func importHistory(
        _ pages: [ImportedPage], progress: @Sendable (Int) -> Void = { _ in }
    ) async throws -> Int {
        guard !pages.isEmpty else { return 0 }
        let generation = await historyRecorder.generation
        var changed = 0
        var done = 0
        for start in stride(from: 0, to: pages.count, by: FixedChoices.importBatchSize) {
            try Task.checkCancellation()
            let batch = Array(pages[start..<min(pages.count, start + FixedChoices.importBatchSize)])
            changed += try await historyRecorder.importBatch(generation: generation) { writer in
                try await writer.write { db in try Self.writeImported(batch, in: db) }
            }
            done += batch.count
            progress(done)
        }
        return changed
    }

    private static func writeImported(_ pages: [ImportedPage], in db: Database) throws -> Int {
        let tolerance = HistoryChange.visitDateTolerance
        let findImported = try db.cachedStatement(
            sql: "SELECT id, visitedAt FROM \(Schema.historyVisit) WHERE url = ? AND count IS NOT NULL LIMIT 1")
        let findVisit = try db.cachedStatement(
            sql: "SELECT 1 FROM \(Schema.historyVisit) WHERE url = ? AND visitedAt BETWEEN ? AND ? LIMIT 1")
        let insert = try db.cachedStatement(
            sql: "INSERT INTO \(Schema.historyVisit) (url, title, visitedAt, kind, count) VALUES (?, ?, ?, ?, ?)")
        let update = try db.cachedStatement(
            sql: "UPDATE \(Schema.historyVisit) SET title = ?, visitedAt = ?, count = ? WHERE id = ?")
        var changed = 0
        for page in pages {
            let url = page.url.absoluteString
            if let count = page.count {
                let count = max(1, count)
                if let row = try Row.fetchOne(findImported, arguments: [url]) {
                    let stored: Date = row["visitedAt"]
                    // The same export again, or an older one: nothing to change.
                    guard page.date.timeIntervalSince(stored) > tolerance else { continue }
                    let id: Int64 = row["id"]
                    try update.execute(arguments: [page.title, page.date, count, id])
                } else {
                    try insert.execute(arguments: [url, page.title, page.date, VisitKind.link.rawValue, count])
                }
            } else {
                let seen = try Row.fetchOne(
                    findVisit, arguments: [url, page.date.addingTimeInterval(-tolerance), page.date.addingTimeInterval(tolerance)]
                ) != nil
                guard !seen else { continue }
                try insert.execute(arguments: [url, page.title, page.date, VisitKind.link.rawValue, nil])
            }
            try HistoryPlace.rebuild(url: url, in: db)
            changed += 1
        }
        return changed
    }

    /// How many favorites, history pages and reading list pages the database holds; for the
    /// start screen's import offer and tests.
    public func keptCounts() async throws -> (favorites: Int, historyPages: Int, readingList: Int) {
        try await writer.read { db in
            (
                try Favorite.fetchCount(db),
                try Int.fetchOne(db, sql: "SELECT count(*) FROM \(Schema.historyPlace)") ?? 0,
                try ReadingListItem.fetchCount(db)
            )
        }
    }
}
