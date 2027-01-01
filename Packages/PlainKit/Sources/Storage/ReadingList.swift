import BrowserCore
import Foundation
import PlainSQLite

/// A page saved to read later, unread until it is opened from the reading list. Its reader copy,
/// when the page had an article, is stored apart (`AppDatabase.savedCopy(for:)`), so lists never
/// read it.
public struct ReadingListItem: Hashable, Sendable, Codable, Identifiable {
    public var id: Int64?
    public var url: URL
    /// The URL as people type it, for the full-text index (`HistoryPlace.searchableAddress`).
    var address: String
    public var title: String?
    public var siteName: String?
    public var excerpt: String?
    public var addedAt: Date
    /// When it was opened from the list (or marked read); nil while unread.
    public var readAt: Date?
    /// The saved copy's length in characters; nil when the page was saved as a link only.
    public var copyLength: Int?

    public var isRead: Bool { readAt != nil }
    public var hasCopy: Bool { copyLength != nil }

    /// Minutes to read the saved copy (at least 1), or nil without one.
    public var readingMinutes: Int? {
        copyLength.map { max(1, Int((Double($0) / Double(FixedChoices.readingCharactersPerMinute)).rounded())) }
    }
}

public struct SavedPage: Sendable {
    public var url: URL
    public var title: String?
    public var siteName: String?
    public var excerpt: String?
    /// The reader copy, encoded by the caller (the reader's article as JSON), or nil.
    public var copy: Data?
    public var copyLength: Int?

    public init(
        url: URL, title: String?, siteName: String? = nil, excerpt: String? = nil, copy: Data? = nil, copyLength: Int? = nil
    ) {
        self.url = url
        self.title = title
        self.siteName = siteName
        self.excerpt = excerpt
        self.copy = copy
        self.copyLength = copyLength
    }
}

extension AppDatabase {
    /// Saves `page` for later, or saves it again: it moves to the top as unread, and a new copy
    /// replaces the old one (without a new copy, the old one stays). The copy is compressed off the
    /// database's queue.
    @discardableResult
    public func saveForLater(_ page: SavedPage, at date: Date = Date()) async throws -> ReadingListItem {
        let compressed = try await Self.compress(page.copy)
        return try await writer.write { db in
            let title = page.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            var item = try Self.readingListItem(url: page.url, in: db)
                ?? ReadingListItem(
                    id: nil, url: page.url, address: HistoryPlace.searchableAddress(page.url), title: nil,
                    siteName: nil, excerpt: nil, addedAt: date, readAt: nil, copyLength: nil
                )
            if let title, !title.isEmpty { item.title = title }
            if let siteName = page.siteName { item.siteName = siteName }
            if let excerpt = page.excerpt { item.excerpt = excerpt }
            item.addedAt = date
            item.readAt = nil
            if compressed != nil { item.copyLength = page.copyLength ?? 0 }
            try item.save(db)
            if let compressed, let id = item.id {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO \(Schema.readingListCopy) (itemID, data) VALUES (?, ?)",
                    arguments: [id, compressed]
                )
            }
            return item
        }
    }

    /// Saves a page kept from another app's share sheet (`ShareSaveImport`) at `date`, in one
    /// transaction, so nothing lands between the check and the save. `notes` are the shares' notes
    /// for this page, oldest first.
    ///
    /// An item added at or after `date` is that save, replayed, or a later one: it stays as it is,
    /// read or not, and the notes it lacks go before its excerpt. An older item, or none, is saved
    /// as `saveForLater` saves it, the notes it lacks after its excerpt. Notes are merged, never
    /// overwritten, and a note already there (a whole paragraph of the excerpt) is not added again.
    @discardableResult
    public func keepShared(url: URL, title: String?, notes: [String] = [], at date: Date) async throws -> ReadingListItem {
        try await writer.write { db in
            let title = title?.trimmingCharacters(in: .whitespacesAndNewlines)
            if var item = try Self.readingListItem(url: url, in: db), item.addedAt.timeIntervalSince(date) > -0.001 {
                let merged = Self.merged(item.excerpt, notes, newer: false)
                if merged != item.excerpt {
                    item.excerpt = merged
                    try item.save(db)
                }
                return item
            }
            var item = try Self.readingListItem(url: url, in: db)
                ?? ReadingListItem(
                    id: nil, url: url, address: HistoryPlace.searchableAddress(url), title: nil,
                    siteName: nil, excerpt: nil, addedAt: date, readAt: nil, copyLength: nil
                )
            if let title, !title.isEmpty { item.title = title }
            item.excerpt = Self.merged(item.excerpt, notes, newer: true)
            item.addedAt = date
            item.readAt = nil
            try item.save(db)
            return item
        }
    }

    /// Puts every commit so far on disk for good (`wal_checkpoint(FULL)`). The database runs
    /// `synchronous=NORMAL`, so an ordinary commit can still be lost to a power cut; a caller that
    /// deletes its only other copy of the data waits for this first. Throws SQLITE_BUSY while a
    /// reader holds an old snapshot: try again later.
    public func makeDurable() async throws {
        try await writer.writeWithoutTransaction { db in
            try db.checkpoint(.full)
        }
    }

    /// The `notes` (oldest first) that `excerpt` does not hold yet, joined to it as paragraphs:
    /// after it when `newer`, else before it.
    static func merged(_ excerpt: String?, _ notes: [String], newer: Bool) -> String? {
        var added: [String] = []
        for note in notes where !note.isEmpty && !holds(excerpt, note) && !added.contains(note) {
            added.append(note)
        }
        guard !added.isEmpty else { return excerpt }
        let base = excerpt.flatMap { $0.isEmpty ? nil : $0 }.map { [$0] } ?? []
        return (newer ? base + added : added + base).joined(separator: "\n\n")
    }

    /// Whether `note` is a whole paragraph (or run of paragraphs) of `excerpt`, not just text in it.
    static func holds(_ excerpt: String?, _ note: String) -> Bool {
        guard let excerpt else { return false }
        return excerpt == note || excerpt.hasPrefix(note + "\n\n") || excerpt.hasSuffix("\n\n" + note)
            || excerpt.contains("\n\n" + note + "\n\n")
    }

    public func readingListItem(for url: URL) async throws -> ReadingListItem? {
        try await writer.read { db in
            try Self.readingListItem(url: url, in: db)
        }
    }

    static func readingListItem(url: some DatabaseValueConvertible, in db: Database) throws -> ReadingListItem? {
        try ReadingListItem.fetchOne(
            db,
            sql: "SELECT \(ReadingListItem.table.projection) FROM \"\(Schema.readingListItem)\" WHERE \"url\" = ?",
            arguments: [url])
    }

    public func marks(for url: URL) async throws -> (isFavorite: Bool, isSaved: Bool) {
        try await writer.read { db in
            let favorite = try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM \"\(Schema.favorite)\" WHERE \"url\" = ?", arguments: [url]) ?? 0 > 0
            let saved = try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM \"\(Schema.readingListItem)\" WHERE \"url\" = ?", arguments: [url]) ?? 0 > 0
            return (favorite, saved)
        }
    }

    /// Unread pages first, newest saved first; then read pages, most recently read first. An empty
    /// `query` lists everything; otherwise only pages whose title or address match, with the
    /// address bar's word rules (`HistoryQuery`).
    public func readingList(matching query: String = "", limit: Int = 1_000) async throws -> [ReadingListItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return try await writer.read { db in
                try ReadingListItem.fetchAll(
                    db,
                    sql: """
                    SELECT \(ReadingListItem.table.projection) FROM \(Schema.readingListItem)
                    ORDER BY readAt IS NOT NULL, readAt DESC, addedAt DESC
                    LIMIT ?
                    """,
                    arguments: [limit]
                )
            }
        }
        guard let pattern = HistoryQuery(trimmed).pattern else { return [] }
        return try await writer.read { db in
            try ReadingListItem.fetchAll(
                db,
                sql: """
                SELECT \(ReadingListItem.table.projection(alias: "r")) FROM \(Schema.readingListSearch) s
                JOIN \(Schema.readingListItem) r ON r.id = s.rowid
                WHERE \(Schema.readingListSearch) MATCH ?
                ORDER BY r.readAt IS NOT NULL, r.readAt DESC, r.addedAt DESC
                LIMIT ?
                """,
                arguments: [pattern, limit]
            )
        }
    }

    public func hasUnreadReadingList() async throws -> Bool {
        try await writer.read { db in
            try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM \(Schema.readingListItem) WHERE readAt IS NULL)"
            ) ?? false
        }
    }

    /// Marks the item read (`at` a date) or unread (nil).
    public func setReadingListItemRead(id: Int64, at date: Date?) async throws {
        try await writer.write { db in
            let table = "\"\(Schema.readingListItem)\""
            if let date {
                try db.execute(sql: "UPDATE \(table) SET \"readAt\" = ? WHERE \"id\" = ?", arguments: [date, id])
            } else {
                try db.execute(sql: "UPDATE \(table) SET \"readAt\" = NULL WHERE \"id\" = ?", arguments: [id])
            }
        }
    }

    public func markReadingListRead(url: URL, at date: Date = Date()) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE \"\(Schema.readingListItem)\" SET \"readAt\" = ? WHERE (\"url\" = ?) AND (\"readAt\" IS NULL)",
                arguments: [date, url])
        }
    }

    public func removeReadingListItem(id: Int64) async throws {
        try await writer.write { db in
            _ = try ReadingListItem.deleteOne(db, key: id)
        }
    }

    public func removeFromReadingList(url: URL) async throws {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM \"\(Schema.readingListItem)\" WHERE \"url\" = ?", arguments: [url])
        }
    }

    /// The saved copy of the page at `url` (as the caller encoded it), or nil when it has none.
    /// Decompressed off the database's queue.
    public func savedCopy(for url: URL) async throws -> Data? {
        let compressed = try await writer.read { db in
            try Data.fetchOne(
                db,
                sql: """
                SELECT c.data FROM \(Schema.readingListCopy) c
                JOIN \(Schema.readingListItem) r ON r.id = c.itemID
                WHERE r.url = ?
                """,
                arguments: [url]
            )
        }
        guard let compressed else { return nil }
        return try await Self.decompress(compressed)
    }

    @concurrent
    static func compress(_ data: Data?) async throws -> Data? {
        guard let data else { return nil }
        return try (data as NSData).compressed(using: .lzfse) as Data
    }

    @concurrent
    static func decompress(_ data: Data) async throws -> Data {
        try (data as NSData).decompressed(using: .lzfse) as Data
    }

    /// Saved pages whose title or address match, for the address bar: unread ones are marked
    /// (`PageCandidate.isSaved`) and rank after favorites; read ones match as plain pages, with the
    /// page's history frecency when it has one.
    static func readingListMatches(_ query: HistoryQuery, limit: Int, in db: Database) throws -> [PageCandidate] {
        guard let pattern = query.pattern, limit > 0 else { return [] }
        let statement = try db.cachedStatement(sql: """
            SELECT r.url, r.title, r.readAt IS NULL AS unread, p.frecency
            FROM \(Schema.readingListSearch) s
            JOIN \(Schema.readingListItem) r ON r.id = s.rowid
            LEFT JOIN \(Schema.historyPlace) p ON p.url = r.url
            WHERE \(Schema.readingListSearch) MATCH ?
            ORDER BY unread DESC, r.addedAt DESC
            LIMIT ?
            """)
        return try Row.fetchAll(statement, arguments: [pattern, limit]).compactMap { row in
            guard let url = URL(string: row[0] as String) else { return nil }
            let title: String? = row[1]
            let unread: Bool = row[2]
            let frecency: Double? = row[3]
            return PageCandidate(url: url, title: title, frecency: frecency, isFavorite: false, isSaved: unread)
        }
    }
}
