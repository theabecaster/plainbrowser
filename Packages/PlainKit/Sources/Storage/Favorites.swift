import BrowserCore
import Foundation
import GRDB

/// A page pinned above the keyboard, in the user's order.
public struct Favorite: Hashable, Sendable, Codable, FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = Schema.favorite

    public var id: Int64?
    public var url: URL
    public var title: String?
    /// Sort key; 0 is first. Kept dense (0, 1, 2, ...) by every write.
    public var position: Int

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

extension AppDatabase {
    /// Favorites in display order.
    public func favorites() async throws -> [Favorite] {
        try await writer.read { db in
            try Favorite.order(Column("position")).fetchAll(db)
        }
    }

    /// Adds `url` at the end, or returns the existing favorite for it.
    @discardableResult
    public func addFavorite(url: URL, title: String?) async throws -> Favorite {
        try await writer.write { db in
            if let existing = try Favorite.filter(Column("url") == url).fetchOne(db) { return existing }
            let next = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(position) + 1, 0) FROM \(Schema.favorite)") ?? 0
            var favorite = Favorite(id: nil, url: url, title: title, position: next)
            try favorite.insert(db)
            return favorite
        }
    }

    /// The favorite for `url`, or nil when the page is not a favorite.
    public func favorite(for url: URL) async throws -> Favorite? {
        try await writer.read { db in
            try Favorite.filter(Column("url") == url).fetchOne(db)
        }
    }

    /// Removes the favorite for `url`, if there is one.
    public func removeFavorite(url: URL) async throws {
        try await writer.write { db in
            _ = try Favorite.filter(Column("url") == url).deleteAll(db)
            try Self.renumberFavorites(in: db, order: nil)
        }
    }

    public func renameFavorite(id: Int64, title: String) async throws {
        try await writer.write { db in
            _ = try Favorite.filter(key: id).updateAll(db, Column("title").set(to: title))
        }
    }

    public func removeFavorite(id: Int64) async throws {
        try await writer.write { db in
            _ = try Favorite.deleteOne(db, key: id)
            try Self.renumberFavorites(in: db, order: nil)
        }
    }

    /// Moves the favorite with `id` to `index` (clamped), shifting the others.
    public func moveFavorite(id: Int64, to index: Int) async throws {
        try await writer.write { db in
            var ids = try Int64.fetchAll(db, sql: "SELECT id FROM \(Schema.favorite) ORDER BY position")
            guard let from = ids.firstIndex(of: id) else { return }
            ids.remove(at: from)
            ids.insert(id, at: min(max(0, index), ids.count))
            try Self.renumberFavorites(in: db, order: ids)
        }
    }

    /// Favorites in display order now and after every change, from any writer (the page menu, the
    /// favorites editor, a sync). For the system copies (Spotlight, widgets) that follow the list
    /// without each writer having to tell them. GRDB reads off the main thread; a burst of writes
    /// can arrive as one value. Ends when the consuming task is cancelled.
    public func favoritesChanges() -> AsyncStream<[Favorite]> {
        let observation = ValueObservation
            .tracking { db in try Favorite.order(Column("position")).fetchAll(db) }
            .removeDuplicates()
        let writer = writer
        return AsyncStream { continuation in
            let task = Task {
                do {
                    for try await favorites in observation.values(in: writer) {
                        continuation.yield(favorites)
                    }
                } catch {}
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Case- and diacritic-insensitive form, so "cafe" matches "Café" as in history search.
    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private static func renumberFavorites(in db: Database, order: [Int64]?) throws {
        let ids = try order ?? Int64.fetchAll(db, sql: "SELECT id FROM \(Schema.favorite) ORDER BY position")
        let statement = try db.cachedStatement(sql: "UPDATE \(Schema.favorite) SET position = ? WHERE id = ?")
        for (position, id) in ids.enumerated() {
            try statement.execute(arguments: [position, id])
        }
    }

    /// Favorites whose title or address contains every typed word, in favorites order, with the
    /// page's history frecency attached when it has one. Like history, input shorter than
    /// `FixedChoices.minTitleSearchLength` matches only addresses that start with it.
    ///
    /// At most `limit` pages (`FixedChoices.favoriteMatchLimit`), one per page as the address bar
    /// merges them, in the order it ranks favorites (by frecency, then the favorites' order), so a
    /// short input that matches thousands of imported favorites stops early.
    static func favoriteMatches(
        _ text: String, limit: Int = FixedChoices.favoriteMatchLimit, in db: Database
    ) throws -> [PageCandidate] {
        let words = fold(text).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        let addressOnly = text.count < FixedChoices.minTitleSearchLength
        // An import can bring thousands of favorites (`FixedChoices.importMaxFavorites`), so SQLite
        // narrows them first: a typed ASCII word must appear in the address or title, ignoring
        // ASCII case (`LIKE`). Rows it can't judge pass through to the exact check below: any
        // with a character past ASCII (folding could make it match) or a percent escape in the
        // address (decoded before matching). Words past ASCII skip the narrowing.
        var filters: [String] = []
        var arguments: [String] = []
        func escaped(_ word: String) -> String {
            word.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        }
        if addressOnly {
            // The first word starts the address: right after the scheme, or after its `www.`.
            if let word = words.first, word.allSatisfy(\.isASCII) {
                filters.append("(url LIKE ? ESCAPE '\\' OR url LIKE ? ESCAPE '\\')")
                arguments += ["%://" + escaped(word) + "%", "%://www." + escaped(word) + "%"]
            }
        } else {
            for word in words where word.allSatisfy(\.isASCII) {
                filters.append("haystack LIKE ? ESCAPE '\\'")
                arguments.append("%" + escaped(word) + "%")
            }
        }
        // Favorites whose address starts with the first word come first, so the cut never loses
        // one the address bar would make its top hit.
        var leadsFirst = ""
        var leadArguments: [String] = []
        if let word = words.first, word.allSatisfy(\.isASCII) {
            leadsFirst = "(url LIKE ? ESCAPE '\\' OR url LIKE ? ESCAPE '\\') DESC, "
            leadArguments = ["%://" + escaped(word) + "%", "%://www." + escaped(word) + "%"]
        }
        let narrowing = filters.isEmpty ? "" : """
            WHERE (\(filters.joined(separator: " AND ")))
               OR haystack GLOB '*[^ -~]*' OR instr(url, '%') > 0
            """
        let rows = try Row.fetchCursor(
            db,
            sql: """
            SELECT url, title, frecency, position FROM (
                SELECT f.url AS url, COALESCE(f.title, p.title) AS title, p.frecency AS frecency, f.position AS position,
                       f.url || ' ' || COALESCE(f.title, p.title, '') AS haystack
                FROM \(Schema.favorite) f
                LEFT JOIN \(Schema.historyPlace) p ON p.url = f.url
            )
            \(narrowing)
            ORDER BY \(leadsFirst)frecency IS NULL, frecency DESC, position
            """,
            arguments: StatementArguments(arguments + leadArguments)
        )
        var matches: [(candidate: PageCandidate, position: Int)] = []
        // The cut counts pages as the address bar does (`AddressBarSuggestions.addressKey`):
        // variants of one page (fragments, `www.`, a trailing slash) are one, kept as the address
        // bar's merge keeps them, so they can never crowd a different favorite out.
        var pages: [String: Int] = [:]
        while matches.count < limit, let row = try rows.next() {
            guard let url = URL(string: row["url"]) else { continue }
            let title: String? = row["title"]
            let address = fold(HistoryPlace.searchableAddress(url))
            if addressOnly {
                guard address.hasPrefix(words[0]) else { continue }
            } else {
                let haystack = address + " " + fold(title ?? "")
                guard words.allSatisfy({ haystack.contains($0) }) else { continue }
            }
            let key = AddressBarSuggestions.addressKey(url)
            if let index = pages[key] {
                // As the merge would: the first (best ranked) stays, with a title from a later one
                // when it has none.
                if matches[index].candidate.title?.isEmpty ?? true { matches[index].candidate.title = title }
                continue
            }
            pages[key] = matches.count
            matches.append((PageCandidate(url: url, title: title, frecency: row["frecency"], isFavorite: true), row["position"]))
        }
        // Back in the favorites' own ranking (by frecency, then their order), as the merge expects.
        return matches.sorted { lhs, rhs in
            let left = lhs.candidate.frecency ?? -.infinity, right = rhs.candidate.frecency ?? -.infinity
            return left != right ? left > right : lhs.position < rhs.position
        }.map(\.candidate)
    }
}
