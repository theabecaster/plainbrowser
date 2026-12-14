import BrowserCore
import Foundation
import PlainSQLite

/// A page pinned above the keyboard, in the user's order.
public struct Favorite: Hashable, Sendable, Codable {
    public var id: Int64?
    public var url: URL
    public var title: String?
    /// Sort key; 0 is first. Kept dense (0, 1, 2, ...) by every write.
    public var position: Int
}

extension AppDatabase {
    /// Favorites in display order.
    public func favorites() async throws -> [Favorite] {
        try await writer.read { db in
            try Self.favoritesInOrder(db)
        }
    }

    /// Favorites in display order: the query builder's SQL, with the record's column list in
    /// place of `*`.
    static func favoritesInOrder(_ db: Database) throws -> [Favorite] {
        try Favorite.fetchAll(
            db, sql: "SELECT \(Favorite.table.projection) FROM \"\(Schema.favorite)\" ORDER BY \"position\"")
    }

    /// The favorite for `url`, if any.
    static func favorite(url: some DatabaseValueConvertible, in db: Database) throws -> Favorite? {
        try Favorite.fetchOne(
            db, sql: "SELECT \(Favorite.table.projection) FROM \"\(Schema.favorite)\" WHERE \"url\" = ?", arguments: [url])
    }

    /// Adds `url` at the end, or returns the existing favorite for it.
    @discardableResult
    public func addFavorite(url: URL, title: String?) async throws -> Favorite {
        try await writer.write { db in
            if let existing = try Self.favorite(url: url, in: db) { return existing }
            let next = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(position) + 1, 0) FROM \(Schema.favorite)") ?? 0
            var favorite = Favorite(id: nil, url: url, title: title, position: next)
            try favorite.insert(db)
            return favorite
        }
    }

    /// The favorite for `url`, or nil when the page is not a favorite.
    public func favorite(for url: URL) async throws -> Favorite? {
        try await writer.read { db in
            try Self.favorite(url: url, in: db)
        }
    }

    /// Removes the favorite for `url`, if there is one.
    public func removeFavorite(url: URL) async throws {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM \"\(Schema.favorite)\" WHERE \"url\" = ?", arguments: [url])
            try Self.renumberFavorites(in: db, order: nil)
        }
    }

    public func renameFavorite(id: Int64, title: String) async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE \"\(Schema.favorite)\" SET \"title\" = ? WHERE \"id\" = ?", arguments: [title, id])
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
    /// without each writer having to tell them. The reads run off the main thread; a burst of writes
    /// can arrive as one value. Ends when the consuming task is cancelled.
    public func favoritesChanges() -> AsyncStream<[Favorite]> {
        // The list now, then again after every commit that changed the table; an equal list is
        // not sent twice.
        let observation = writer.observe(tracking: [Schema.favorite], removeDuplicates: true) { db in
            try Self.favoritesInOrder(db)
        }
        return AsyncStream { continuation in
            let task = Task {
                do {
                    for try await favorites in observation {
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
        // narrows them first on `favorite` BEFORE joining `historyPlace`: a typed ASCII word must
        // appear in the address or title, ignoring ASCII case (`LIKE`). Rows it can't judge pass
        // through to the exact check below: any with a character past ASCII (folding could make it
        // match) or a percent escape in the address (decoded before matching). Words past ASCII
        // skip the narrowing.
        func escaped(_ word: String) -> String {
            word.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        }
        // An address that starts with `text`: right after the scheme or a user name, or after
        // `www.` there (`HistoryPlace.searchableAddress` and `addressKey` drop both).
        let leadCondition = "(" + Array(repeating: "f.url LIKE ? ESCAPE '\\'", count: 4).joined(separator: " OR ") + ")"
        func leadPatterns(_ text: String) -> [String] {
            ["%://", "%://www.", "%@", "%@www."].map { $0 + escaped(text) + "%" }
        }
        let narrowing: String
        var arguments: [String] = []
        let cacheable: Bool
        if addressOnly {
            // The first word starts the address: right after the scheme, or after its `www.`.
            // Only `f.url` is tested, so SQLite filters `favorite` before joining `historyPlace`.
            if let word = words.first, word.allSatisfy(\.isASCII) {
                narrowing = """
                    (\(leadCondition))
                       OR f.url GLOB '*[^ -~]*' OR instr(f.url, '%') > 0
                    """
                arguments = leadPatterns(word)
            } else {
                narrowing = ""
            }
            cacheable = true
        } else {
            let asciiWords = words.filter { $0.allSatisfy(\.isASCII) }
            if !asciiWords.isEmpty {
                // Split on `f.title IS NULL` so SQLite evaluates the `f`-only conjunct before
                // probing `historyPlace` (almost all favorites have a title); rows without a
                // favorite title fall through to check `p.title` after the LEFT JOIN.
                let favFilters = asciiWords.map { _ in "(f.url || ' ' || f.title) LIKE ? ESCAPE '\\'" }.joined(separator: " AND ")
                let joinFilters = asciiWords.map { _ in "(f.url || ' ' || COALESCE(p.title, '')) LIKE ? ESCAPE '\\'" }.joined(separator: " AND ")
                narrowing = """
                    (f.title IS NULL OR (\(favFilters)) OR (f.url || ' ' || f.title) GLOB '*[^ -~]*' OR instr(f.url, '%') > 0)
                      AND (f.title IS NOT NULL OR (\(joinFilters)) OR (f.url || ' ' || COALESCE(p.title, '')) GLOB '*[^ -~]*' OR instr(f.url, '%') > 0)
                    """
                let patterns = asciiWords.map { "%" + escaped($0) + "%" }
                arguments = patterns + patterns
            } else {
                narrowing = ""
            }
            cacheable = asciiWords.count <= FixedChoices.favoriteSearchCachedWordLimit
        }
        /// The favorites, in the order the address bar ranks them (frecency, then their order),
        /// narrowed by `condition`.
        func cursor(_ condition: String, _ values: [String], cache: Bool) throws -> RowCursor {
            let whereClause = condition.isEmpty ? "" : "\nWHERE \(condition)"
            let sql = """
                SELECT f.url, COALESCE(f.title, p.title), p.frecency, f.position
                FROM \(Schema.favorite) f
                LEFT JOIN \(Schema.historyPlace) p ON p.url = f.url\(whereClause)
                ORDER BY p.frecency IS NULL, p.frecency DESC, f.position
                """
            if cache {
                let statement = try db.cachedStatement(sql: sql)
                return try Row.fetchCursor(statement, arguments: StatementArguments(values))
            }
            return try Row.fetchCursor(db, sql: sql, arguments: StatementArguments(values))
        }
        /// The row as a candidate when it matches the typed words exactly; nil otherwise.
        func match(_ row: Row) -> (candidate: PageCandidate, position: Int, key: String)? {
            // By index: url, title, frecency, position (the cursor's rows are read in place).
            guard let url = URL(string: row[0] as String) else { return nil }
            let title: String? = row[1]
            let frecency: Double? = row[2]
            let position: Int = row[3]
            let address = fold(HistoryPlace.searchableAddress(url))
            if addressOnly {
                guard address.hasPrefix(words[0]) else { return nil }
            } else {
                let haystack = address + " " + fold(title ?? "")
                guard words.allSatisfy({ haystack.contains($0) }) else { return nil }
            }
            let candidate = PageCandidate(url: url, title: title, frecency: frecency, isFavorite: true)
            return (candidate, position, AddressBarSuggestions.addressKey(url))
        }
        var matches: [(candidate: PageCandidate, position: Int)] = []
        // The cut counts pages as the address bar does (`AddressBarSuggestions.addressKey`):
        // variants of one page (fragments, `www.`, a trailing slash) are one, kept as the address
        // bar's merge keeps them, so they can never crowd a different favorite out.
        var pages: [String: Int] = [:]
        func keep(_ found: (candidate: PageCandidate, position: Int, key: String)) {
            if let index = pages[found.key] {
                // As the merge would: the first (best ranked) stays, with a title from a later one
                // when it has none.
                if matches[index].candidate.title?.isEmpty ?? true { matches[index].candidate.title = found.candidate.title }
                return
            }
            pages[found.key] = matches.count
            matches.append((found.candidate, found.position))
        }
        // The address bar's top hit (`AddressBarSuggestions.topHit`): the best ranked page whose
        // address starts with the text, and, while the text is still a host, that host's own page.
        let prefix = AddressBarSuggestions.normalizedPrefix(text.trimmingCharacters(in: .whitespacesAndNewlines))
        var lead: String?
        var cut = false
        do {
            let rows = try cursor(narrowing, arguments, cache: cacheable)
            while let row = try rows.next() {
                guard let found = match(row) else { continue }
                guard matches.count < limit || pages[found.key] != nil else {
                    cut = true
                    break
                }
                if lead == nil, let prefix, found.key.hasPrefix(prefix) { lead = found.key }
                keep(found)
            }
        }
        // Past the cut, that top hit is kept whatever ranks above it: read only when the pages
        // kept have none (the first one in this order is the address bar's).
        if cut, let prefix {
            if lead == nil {
                var condition = narrowing
                var values = arguments
                if prefix.allSatisfy(\.isASCII) {
                    condition = condition.isEmpty ? leadCondition : "(\(condition)) AND \(leadCondition)"
                    values += leadPatterns(prefix)
                }
                let leads = try cursor(condition, values, cache: cacheable)
                while let row = try leads.next() {
                    guard let found = match(row), found.key.hasPrefix(prefix) else { continue }
                    keep(found)
                    lead = found.key
                    break
                }
            }
            // Still a host, and the top hit is a deeper page: the host's own page. SQLite keeps
            // the favorites whose address holds the host anywhere (any spelling the key reduces to
            // it: scheme, `www.`, slashes, a fragment, a user name); the key decides.
            if let lead, !prefix.contains("/"), !prefix.contains("?") {
                let host = AddressBarSuggestions.siteKey(lead)
                if host.hasPrefix(prefix), lead != host, pages[host] == nil {
                    let site = try cursor("f.url LIKE ? ESCAPE '\\'", ["%" + escaped(host) + "%"], cache: true)
                    while let row = try site.next() {
                        if let root = match(row), root.key == host { keep(root); break }
                    }
                }
            }
        }
        // Back in the favorites' own ranking (by frecency, then their order), as the merge expects.
        return matches.sorted { lhs, rhs in
            let left = lhs.candidate.frecency ?? -.infinity, right = rhs.candidate.frecency ?? -.infinity
            return left != right ? left > right : lhs.position < rhs.position
        }.map(\.candidate)
    }
}
