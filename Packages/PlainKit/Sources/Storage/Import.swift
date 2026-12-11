import BrowserCore
import Foundation
import PlainSQLite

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

/// What a batched import wrote, and why it stopped early if it did. Batches already written
/// stay, so a stopped import still reports them.
public struct ImportWrite: Sendable, Equatable {
    public enum Stop: Sendable, Equatable {
        /// Cancelled between batches.
        case cancelled
        /// History was deleted or cleared since the import began.
        case historyCleared
    }

    public var added = 0
    public var stop: Stop?

    public init(added: Int = 0, stop: Stop? = nil) {
        self.added = added
        self.stop = stop
    }
}

extension AppDatabase {
    /// The history writer's generation now (`HistoryRecorder`): pass it to `importHistory` from
    /// when the whole import began, so a clear at any point of it stops its history.
    public func importGeneration() async -> Int {
        await historyRecorder.generation
    }

    /// Adds the favorites not already there, after the existing ones in the given order, at most
    /// `limit`. Returns how many were added and how many new ones were over the limit. One write:
    /// favorites are a short list.
    public func importFavorites(
        _ favorites: [ImportedFavorite], limit: Int = FixedChoices.importMaxFavorites
    ) async throws -> (added: Int, overLimit: Int) {
        guard !favorites.isEmpty else { return (0, 0) }
        return try await writer.write { db in
            var known = Set(try String.fetchAll(db, sql: "SELECT url FROM \(Schema.favorite)").map(Self.favoriteKey))
            var next = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(position) + 1, 0) FROM \(Schema.favorite)") ?? 0
            var added = 0
            var overLimit = 0
            for item in favorites {
                guard known.insert(Self.favoriteKey(item.url.absoluteString)).inserted else { continue }
                guard added < limit else { overLimit += 1; continue }
                var favorite = Favorite(id: nil, url: item.url, title: item.title, position: next)
                try favorite.insert(db)
                next += 1
                added += 1
            }
            return (added, overLimit)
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
    /// copy. Cancelling stops between batches; what was written is counted.
    public func importReadingList(_ items: [ImportedReadingItem]) async throws -> ImportWrite {
        var result = ImportWrite()
        for start in stride(from: 0, to: items.count, by: FixedChoices.importBatchSize) {
            guard !Task.isCancelled else { result.stop = .cancelled; return result }
            let batch = items[start..<min(items.count, start + FixedChoices.importBatchSize)]
            let added: Int
            do {
                added = try await Self.writeReadingList(batch, to: writer)
            } catch is CancellationError {
                result.stop = .cancelled
                return result
            }
            result.added += added
        }
        return result
    }

    private static func writeReadingList(_ batch: ArraySlice<ImportedReadingItem>, to writer: any DatabaseWriter) async throws -> Int {
        try await writer.write { db in
            var added = 0
            for item in batch {
                let saved = try Int.fetchOne(
                    db, sql: "SELECT COUNT(*) FROM \"\(Schema.readingListItem)\" WHERE \"url\" = ?", arguments: [item.url]) ?? 0
                guard saved == 0 else { continue }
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

    /// Merges `pages` into history, `FixedChoices.importBatchSize` at a time, each batch its own
    /// short write through the one history writer (`historyRecorder`), so page visits and the
    /// address bar never wait long. Returns how many pages were added or updated.
    ///
    /// Never doubles: a page with a `count` keeps one imported row per address, replaced only by
    /// a newer one (a later export); a single visit at the same address and moment as a stored one
    /// is skipped. Visits Plain recorded itself are never touched. A delete or clear of history
    /// since `generation` (`importGeneration()`, taken when the whole import began; now when nil)
    /// stops it: what it wrote before is cleared with the rest, and nothing after is written.
    /// Cancelling stops it between batches.
    ///
    /// - Parameter progress: pages handled so far, after each batch.
    public func importHistory(
        _ pages: [ImportedPage], generation: Int? = nil, progress: @Sendable (Int) -> Void = { _ in }
    ) async throws -> ImportWrite {
        var result = ImportWrite()
        guard !pages.isEmpty else { return result }
        let generation = if let generation { generation } else { await historyRecorder.generation }
        var done = 0
        for start in stride(from: 0, to: pages.count, by: FixedChoices.importBatchSize) {
            guard !Task.isCancelled else { result.stop = .cancelled; return result }
            let batch = Array(pages[start..<min(pages.count, start + FixedChoices.importBatchSize)])
            do {
                result.added += try await historyRecorder.importBatch(generation: generation) { writer in
                    try await writer.write { db in try Self.writeImported(batch, in: db) }
                }
            } catch is HistoryImportStopped {
                result.stop = .historyCleared
                return result
            } catch is CancellationError {
                result.stop = .cancelled
                return result
            }
            done += batch.count
            progress(done)
        }
        return result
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
        var touched: Set<String> = []
        for page in pages {
            let url = page.url.absoluteString
            if let count = page.count {
                let count = min(max(1, count), FixedChoices.importMaxVisitCount)
                if let imported = try Self.importedVisit(findImported, url: url) {
                    // The same export again, or an older one: nothing to change.
                    guard page.date.timeIntervalSince(imported.visitedAt) > tolerance else { continue }
                    try update.execute(arguments: [page.title, page.date, count, imported.id])
                } else {
                    try insert.execute(arguments: [url, page.title, page.date, VisitKind.link.rawValue, count])
                }
            } else {
                let seen = try Int.fetchOne(
                    findVisit, arguments: [url, page.date.addingTimeInterval(-tolerance), page.date.addingTimeInterval(tolerance)]
                ) != nil
                guard !seen else { continue }
                try insert.execute(arguments: [url, page.title, page.date, VisitKind.link.rawValue, nil])
            }
            touched.insert(url)
            changed += 1
        }
        // Once per page, however many of its visits the batch held (Takeout lists each visit).
        for url in touched { try HistoryPlace.rebuild(url: url, in: db) }
        return changed
    }

    /// The imported row for `url` (`findImported`: id, visitedAt), read by position and strictly
    /// (`Row.strictValue`). The statement is reset before this returns, so the caller can write
    /// the row.
    private static func importedVisit(_ findImported: Statement, url: String) throws -> (id: Int64, visitedAt: Date)? {
        let cursor = try Row.fetchCursor(findImported, arguments: [url])
        guard let row = try cursor.next() else { return nil }
        return (row.strictValue(at: 0), row.strictValue(at: 1))
    }

    /// How many favorites, history pages and reading list pages the database holds; for the
    /// start screen's import offer and tests.
    public func keptCounts() async throws -> (favorites: Int, historyPages: Int, readingList: Int) {
        try await writer.read { db in
            (
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \"\(Schema.favorite)\"") ?? 0,
                try Int.fetchOne(db, sql: "SELECT count(*) FROM \(Schema.historyPlace)") ?? 0,
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \"\(Schema.readingListItem)\"") ?? 0
            )
        }
    }
}
