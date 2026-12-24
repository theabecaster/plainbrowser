import BrowserCore
import Foundation
import PlainSQLite

/// A change to history, applied in order as part of a batch (see `HistoryRecorder`).
public enum HistoryChange: Hashable, Sendable {
    /// The user saw `url`.
    case visit(HistoryVisit)
    /// The page at `url` reported its title, usually after the visit was recorded. With
    /// `visitedAt`, it names that visit only, and nothing when that visit is gone (cleared), so
    /// a title can never land on an older visit. Without it, it names the newest visit.
    case title(String, url: URL, visitedAt: Date? = nil)
    /// The user typed `input` in the address bar and picked the suggestion for `url`.
    case pick(input: String, url: URL, at: Date)
    /// Trackers were blocked on `site` (`PrivacyReportSite`) at `at`: the Privacy Report.
    case trackers([String], site: String, at: Date)

    var url: URL? {
        switch self {
        case .visit(let visit): visit.url
        case .title(_, let url, _): url
        case .pick(_, let url, _): url
        case .trackers: nil
        }
    }

    /// Stored dates keep milliseconds; a visit's own date matches within this.
    static let visitDateTolerance: TimeInterval = 0.002
}

extension HistoryPlace {
    /// Recomputes the place for `url` from its visits: count, last visit, frecency and the title
    /// of its newest titled visit. A place with no visits left goes, with its address-bar picks;
    /// a place not yet stored is made (an import). An imported visit (a row with a count, see
    /// `AppDatabase.importHistory`) stands for that many visits and weighs as many, up to
    /// `FixedChoices.importVisitWeightCap`.
    static func rebuild(url: String, in db: Database) throws {
        // One pass over the page's visits (borrowed cursor, cached statement) computes count,
        // last visit, frecency and the newest non-empty title without materializing rows.
        // Secondary `id DESC` makes the last non-empty title on equal timestamps pick the
        // lowest-id row, matching the prior `ORDER BY visitedAt DESC LIMIT 1` tie-breaker.
        let select = try db.cachedStatement(
            sql: "SELECT visitedAt, kind, count, title FROM \(Schema.historyVisit) WHERE url = ? ORDER BY visitedAt ASC, id DESC"
        )
        var last: Date?
        var count = 0
        var frecency: Double?
        var title: String?
        do {
            let cursor = try Row.fetchCursor(select, arguments: [url])
            // Columns by position: visitedAt, kind, count, title.
            while let row = try cursor.next() {
                let visitedAt: Date = row[0]
                last = visitedAt
                let kind = VisitKind(rawValue: row[1]) ?? .link
                let stored: Int? = row[2]
                let stands = stored.map { min($0, FixedChoices.importMaxVisitCount) }
                count += max(1, stands ?? 1)
                let weight = kind.weight * Double(min(max(1, stands ?? 1), FixedChoices.importVisitWeightCap))
                frecency = Frecency.adding(visitAt: visitedAt, weight: weight, to: frecency)
                if let rowTitle: String = row[3], !rowTitle.isEmpty {
                    title = rowTitle
                }
            }
        }
        guard let last else {
            let deletePlace = try db.cachedStatement(sql: "DELETE FROM \(Schema.historyPlace) WHERE url = ?")
            try deletePlace.execute(arguments: [url])
            try InputHistory.delete(url: url, in: db)
            return
        }
        let update = try db.cachedStatement(
            sql: "UPDATE \(Schema.historyPlace) SET visitCount = ?, lastVisitedAt = ?, frecency = ?, title = ? WHERE url = ?"
        )
        try update.execute(arguments: [count, last, frecency ?? 0, title, url])
        guard db.changesCount == 0, let pageURL = URL(string: url) else { return }
        var place = HistoryPlace(
            url: pageURL, address: searchableAddress(pageURL), title: title, visitCount: count,
            lastVisitedAt: last, frecency: frecency ?? 0
        )
        try place.insert(db)
    }

    /// The URL as people type it: no scheme, no `www.`, no trailing slash or fragment.
    static func searchableAddress(_ url: URL) -> String {
        var text = url.absoluteString
        if let scheme = url.scheme, let range = text.range(of: scheme + "://", options: [.anchored, .caseInsensitive]) {
            text.removeSubrange(range)
        }
        if text.lowercased().hasPrefix("www.") { text.removeFirst(4) }
        if let hash = text.firstIndex(of: "#") { text = String(text[..<hash]) }
        while text.hasSuffix("/") { text.removeLast() }
        return text.removingPercentEncoding ?? text
    }
}

extension AppDatabase {
    // Direct writes are internal: `historyRecorder` is the one owner of history writes, so a
    // delete can never race a batch still waiting in its buffer. The public deletes below go
    // through it.

    func record(_ visit: HistoryVisit) async throws {
        try await apply([.visit(visit)])
    }

    /// Applies history changes in order, in one transaction.
    func apply(_ changes: [HistoryChange]) async throws {
        try await Self.apply(changes, to: writer)
    }

    static func apply(_ changes: [HistoryChange], to writer: any DatabaseWriter) async throws {
        guard !changes.isEmpty else { return }
        try await writer.write { db in
            // A history delete from another device covers visits made before it reached here (one
            // recorded late, still queued in the shell): they never come back (docs/decisions.md,
            // "iCloud sync"). Usually none, one small read per batch.
            let clears = try historyClears(in: db)
            for change in changes {
                switch change {
                case .visit(var visit):
                    let address = visit.url.absoluteString
                    if clears.contains(where: { $0.covers(url: address, at: visit.visitedAt) }) { continue }
                    try visit.insert(db)
                    try HistoryPlace.recordVisit(
                        url: visit.url, title: visit.title, at: visit.visitedAt, weight: visit.kind.weight, in: db)
                case .pick(let input, let url, let date):
                    try InputHistory.recordPick(input: input, url: url, at: date, in: db)
                case .trackers(let trackers, let site, let date):
                    try PrivacyReportRows.record(trackers, site: site, at: date, in: db)
                case .title(let title, let url, let visitedAt):
                    guard !title.isEmpty else { continue }
                    // Name the visit, so the History screen shows the title.
                    if let visitedAt {
                        let tolerance = HistoryChange.visitDateTolerance
                        try db.execute(
                            sql: """
                            UPDATE \(Schema.historyVisit) SET title = ?
                            WHERE url = ? AND visitedAt BETWEEN ? AND ?
                            """,
                            arguments: [
                                title, url,
                                visitedAt.addingTimeInterval(-tolerance), visitedAt.addingTimeInterval(tolerance),
                            ]
                        )
                        // That visit was cleared: the title must not reach the page's other visits.
                        guard db.changesCount > 0 else { continue }
                    } else {
                        try db.execute(
                            sql: """
                            UPDATE \(Schema.historyVisit) SET title = ?
                            WHERE id = (SELECT id FROM \(Schema.historyVisit) WHERE url = ? ORDER BY visitedAt DESC LIMIT 1)
                            """,
                            arguments: [title, url]
                        )
                    }
                    try db.execute(
                        sql: "UPDATE \"\(Schema.historyPlace)\" SET \"title\" = ? WHERE \"url\" = ?", arguments: [title, url])
                }
            }
        }
    }

    /// Removes every visit to `url`, written at once (see `HistoryRecorder.deleteHistory`).
    static func deleteHistory(for url: URL, in writer: any DatabaseWriter) async throws {
        try await writer.write { db in
            // Every device signed in to iCloud deletes it too (docs/decisions.md, "iCloud sync").
            try SyncSchema.recordHistoryClear(url: url.absoluteString, from: nil, to: Date(), in: db)
            try db.execute(sql: "DELETE FROM \"\(Schema.historyVisit)\" WHERE \"url\" = ?", arguments: [url])
            try db.execute(sql: "DELETE FROM \"\(Schema.historyPlace)\" WHERE \"url\" = ?", arguments: [url])
            try InputHistory.delete(url: url.absoluteString, in: db)
            // The Privacy Report keeps sites, not pages: a page's site goes with it.
            if let host = url.host() { try PrivacyReportRows.delete(site: PrivacyReportSite.name(forHost: host), in: db) }
        }
    }

    /// Removes visits made at or after `start`, or all history when `start` is nil, written at
    /// once (see `HistoryRecorder.clearHistory`). The full-text index follows through its
    /// triggers.
    ///
    /// A page with older visits left keeps its row, with its count, last visit and frecency
    /// rebuilt from those visits, so the address bar ranks it as if the cleared visits never
    /// happened.
    static func clearHistory(since start: Date?, in writer: any DatabaseWriter) async throws {
        try await writer.write { db in
            try SyncSchema.recordHistoryClear(url: nil, from: start, to: Date(), in: db)
            guard let start else {
                try db.execute(sql: "DELETE FROM \"\(Schema.historyVisit)\"")
                try db.execute(sql: "DELETE FROM \"\(Schema.historyPlace)\"")
                // Each row's removal left a delete marker in the full-text indexes; with no
                // content left, emptying them outright lets compaction give all their pages back.
                for index in [Schema.historyRanked, Schema.historyLead, Schema.historySearch] {
                    guard try db.tableExists(index) else { continue }
                    try db.execute(sql: "INSERT INTO \(index)(\(index)) VALUES('delete-all')")
                }
                try db.execute(sql: "DELETE FROM \(Schema.inputHistory)")
                try db.execute(sql: "DELETE FROM \(Schema.trackerBlock)")
                return
            }
            // The Privacy Report's rows touched in the cleared time go with it.
            try db.execute(sql: "DELETE FROM \(Schema.trackerBlock) WHERE lastBlockedAt >= ?", arguments: [start])
            // Picks made in the cleared time go with it.
            try db.execute(sql: "DELETE FROM \(Schema.inputHistory) WHERE lastUsedAt >= ?", arguments: [start])
            let urls = try String.fetchAll(
                db, sql: "SELECT DISTINCT url FROM \(Schema.historyVisit) WHERE visitedAt >= ?", arguments: [start]
            )
            try db.execute(sql: "DELETE FROM \"\(Schema.historyVisit)\" WHERE \"visitedAt\" >= ?", arguments: [start])
            try rebuildPlaces(urls, in: db)
        }
    }

    /// Rebuilds the pages of `urls` after some of their visits went (`HistoryPlace.rebuild`): a
    /// page with visits left keeps its row from them; one with none goes, with its picks.
    static func rebuildPlaces(_ urls: [String], in db: Database) throws {
        for url in urls { try HistoryPlace.rebuild(url: url, in: db) }
    }

    /// Removes every visit to `url`, including visits still buffered in `historyRecorder`.
    public func deleteHistory(for url: URL) async throws {
        try await historyRecorder.deleteHistory(for: url)
    }

    /// Removes visits made since `start`, or all history when `start` is nil, including visits
    /// still buffered in `historyRecorder`.
    ///
    /// Clearing everything also compacts the database file soon after, off the main thread, so
    /// the deleted rows do not linger on disk (see `Maintenance.swift`).
    public func clearHistory(since start: Date?) async throws {
        try await historyRecorder.clearHistory(since: start)
        if start == nil { await maintenance.scheduleCompaction() }
    }

    /// Visits for the History screen, newest first. An empty `query` means every visit;
    /// otherwise only visits to pages whose title or address match it, through the same
    /// full-text index and word rules as the address bar.
    public func visits(matching query: String, limit: Int) async throws -> [HistoryVisit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return try await recentVisits(limit: limit) }
        guard let pattern = HistoryQuery(trimmed).pattern, limit > 0 else { return [] }
        let historyIndex = historyIndex
        return try await writer.read { db in
            // Either index finds the same pages; the first one joins on the page's id.
            let firstIndex = try historyIndex.readsFirstIndex(db)
            let (index, key) = firstIndex ? (Schema.historySearch, "id") : (Schema.historyRanked, "searchOrder")
            // The index finds the pages; their visits come from `historyVisit_on_url`, and the
            // newest `limit` are kept with a top-N sort.
            return try HistoryVisit.fetchAll(
                db,
                sql: """
                SELECT \(HistoryVisit.table.projection(alias: "v")) FROM \(Schema.historyVisit) v
                WHERE v.url IN (
                    SELECT p.url FROM \(index) s
                    JOIN \(Schema.historyPlace) p ON p.\(key) = s.rowid
                    WHERE \(index) MATCH ?
                )
                ORDER BY v.visitedAt DESC
                LIMIT ?
                """,
                arguments: [pattern, limit]
            )
        }
    }

    /// The hosts of the most used pages (`limit` by frecency, through its index) and of every
    /// favorite, lowercased, exactly as visited (`www.` kept): what a typed address that can't be
    /// found is compared with (`HostCorrection`). Read from each page's stored URL, parsed as a
    /// URL, never from the searchable address (decoded, so `a.com%2F@b.com` would read as
    /// `a.com`). One bounded read, off the main thread.
    public func knownHosts(limit: Int = FixedChoices.correctionHistoryPages) async throws -> Set<String> {
        try await writer.read { db in
            var hosts = Set<String>()
            let urls = try String.fetchAll(
                db, sql: "SELECT url FROM \(Schema.historyPlace) ORDER BY frecency DESC LIMIT ?", arguments: [limit]
            )
            let favorites = try Self.favoritesInOrder(db).map(\.url)
            for url in urls.compactMap(URL.init(string:)) + favorites {
                guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                      let host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty
                else { continue }
                hosts.insert(host)
            }
            return hosts
        }
    }

    /// The newest visits first.
    public func recentVisits(limit: Int) async throws -> [HistoryVisit] {
        try await writer.read { db in
            try Self.newestVisits(limit, in: db)
        }
    }

    /// The newest `limit` visits, newest first.
    static func newestVisits(_ limit: Int, in db: Database) throws -> [HistoryVisit] {
        try HistoryVisit.fetchAll(
            db,
            sql: """
            SELECT \(HistoryVisit.table.projection) FROM "\(Schema.historyVisit)" ORDER BY "visitedAt" DESC LIMIT \(limit)
            """
        )
    }

    /// The pages visited most recently, newest first, one per address (as the address bar
    /// dedupes them), for the focused address bar before typing. Reads the newest visits through
    /// the `visitedAt` index (a bounded scan, the same cost at 100k visits as at 100), so a page
    /// visited many times in a row still takes one place. A visit without a title takes its
    /// page's.
    public func recentPages(limit: Int) async throws -> [PageCandidate] {
        guard limit > 0 else { return [] }
        return try await writer.read { db in
            let visits = try Self.newestVisits(FixedChoices.recentPagesScan, in: db)
            var seen: Set<String> = []
            var pages: [PageCandidate] = []
            for visit in visits {
                let key = AddressBarSuggestions.addressKey(visit.url)
                guard seen.insert(key).inserted else { continue }
                pages.append(PageCandidate(url: visit.url, title: visit.title, frecency: nil, isFavorite: false))
                if pages.count == limit { break }
            }
            let untitled = pages.filter { ($0.title ?? "").isEmpty }.map(\.url.absoluteString)
            guard !untitled.isEmpty else { return pages }
            let marks = Array(repeating: "?", count: untitled.count).joined(separator: ",")
            let rows = try Row.fetchAll(
                db, sql: "SELECT url, title FROM \(Schema.historyPlace) WHERE url IN (\(marks))",
                arguments: StatementArguments(untitled)
            )
            var titles: [String: String] = [:]
            for row in rows {
                let url: String? = row[0]
                let title: String? = row[1]
                if let url, let title { titles[url] = title }
            }
            for index in pages.indices where (pages[index].title ?? "").isEmpty {
                pages[index].title = titles[pages[index].url.absoluteString]
            }
            return pages
        }
    }

    /// History pages whose title or address contain words starting with each typed word. Pages
    /// whose address starts with the typed text come first, so the address bar's top hit is never
    /// crowded out; the rest follow by frecency. This is the address bar's query; it must stay
    /// under 16 ms at p95 with 100k pages (docs/plan.md, section 2).
    public func searchHistory(_ text: String, limit: Int = FixedChoices.maxPageSuggestions) async throws -> [PageCandidate] {
        let query = HistoryQuery(text)
        let historyIndex = historyIndex
        return try await writer.read { db in
            try Self.historyMatches(
                query, limit: limit, firstIndex: historyIndex.readsFirstIndex(db), in: db)
        }
    }

    /// History, favorite and reading list matches for the address bar, read in one consistent
    /// snapshot. Feed the result to `AddressBarSuggestions.merge` with the engine's suggestions; it
    /// deduplicates and trims to the final page count.
    public func addressBarCandidates(
        for text: String, historyLimit: Int = FixedChoices.maxPageSuggestions
    ) async throws -> (history: [PageCandidate], favorites: [PageCandidate], saved: [PageCandidate]) {
        let query = HistoryQuery(text)
        let historyIndex = historyIndex
        return try await writer.read { db in
            var history = try Self.historyMatches(
                query, limit: historyLimit, firstIndex: historyIndex.readsFirstIndex(db), in: db)
            // The site itself, so `AddressBarSuggestions` can make it the top hit even when deep
            // pages on it rank higher.
            var keys = history.map { AddressBarSuggestions.addressKey($0.url) }
            if let site = try Self.siteMatch(query, in: db) {
                let key = AddressBarSuggestions.addressKey(site.url)
                if !keys.contains(key) {
                    history.append(site)
                    keys.append(key)
                }
            }
            // Pages picked before for input like this one, marked on the row already there.
            for picked in try InputHistory.matches(for: query.inputKey, in: db) {
                if let index = keys.firstIndex(of: AddressBarSuggestions.addressKey(picked.url)) {
                    history[index].adaptiveUse = max(history[index].adaptiveUse ?? 0, picked.adaptiveUse ?? 0)
                } else {
                    history.append(picked)
                    keys.append(AddressBarSuggestions.addressKey(picked.url))
                }
            }
            let favorites = try Self.favoriteMatches(query.text, in: db)
            let saved = try Self.readingListMatches(query, limit: historyLimit, in: db)
            return (history, favorites, saved)
        }
    }

    /// The best root page (`github.com`, no path) whose address starts with the typed text, while
    /// the text can still be a host. Nil once it has a path or a space, or when no such page is in
    /// history. A range scan on the partial index of root pages (`historyPlace_sites`), so it costs
    /// the same at 100k pages as at 100.
    static func siteMatch(_ query: HistoryQuery, in db: Database) throws -> PageCandidate? {
        guard let prefix = query.addressPrefix?.lowercased(), !prefix.contains("/"), !prefix.contains("?") else {
            return nil
        }
        // The `instr` terms repeat the index's WHERE clause, so SQLite can use it.
        let statement = try db.cachedStatement(sql: """
            SELECT url, title, frecency FROM \(Schema.historyPlace) INDEXED BY historyPlace_sites
            WHERE address >= ? AND address < ?
              AND instr(address, '/') = 0 AND instr(address, '?') = 0
            ORDER BY frecency DESC
            LIMIT 1
            """)
        // The cursor resets the statement when it goes.
        guard let row = try Row.fetchCursor(statement, arguments: [prefix, prefix + "\u{10FFFF}"]).next() else { return nil }
        return siteCandidate(row)
    }

    /// The site of `siteMatch`'s row, by position: url, title, frecency. The URL is read and
    /// checked first, so a row whose URL is no URL is passed over without its other columns being
    /// read. Each value converts strictly (`Row.strictValue`); a NULL title or frecency is nil.
    static func siteCandidate(_ row: Row) -> PageCandidate? {
        guard let url = URL(string: row.strictValue(at: 0)) else { return nil }
        return PageCandidate(
            url: url, title: row.strictValueIfPresent(at: 1), frecency: row.strictValueIfPresent(at: 2), isFavorite: false)
    }

    /// First fetch window, as a multiple of the pages wanted: twice almost always holds enough
    /// distinct pages after variants are merged.
    static let initialFetchFactor = 2
    /// How much the window grows when variants of one page fill it, so the rare retry converges
    /// in a step or two.
    static let fetchGrowthFactor = 4

    /// Up to `limit` distinct pages, best first: pages whose address starts with the typed text,
    /// then the rest, each by frecency. Variants of one page (http and https, with and without
    /// www., trailing slash, fragments) count once, using the same key as `AddressBarSuggestions`,
    /// so they can't crowd other pages out. `firstIndex` reads the index from before
    /// `HistorySearchIndex`, while pages are still moving out of it.
    static func historyMatches(
        _ query: HistoryQuery, limit: Int, firstIndex: Bool = false, in db: Database
    ) throws -> [PageCandidate] {
        guard limit > 0, let pattern = query.pattern else { return [] }
        let like = query.addressPrefix.map { HistoryQuery.escapeLike($0) + "%" }
        // When variants eat into the window, fetch again with a bigger one; the cost grows only
        // for that rare case.
        var fetch = initialFetchFactor * limit
        while true {
            let rows = try firstIndex
                ? firstIndexRows(pattern, like: like, fetch: fetch, in: db)
                : rankedRows(query, pattern: pattern, like: like, fetch: fetch, in: db)
            var seen = Set<String>()
            var pages: [PageCandidate] = []
            for row in rows {
                guard let url = URL(string: row.url),
                      seen.insert(AddressBarSuggestions.addressKey(url)).inserted
                else { continue }
                pages.append(PageCandidate(url: url, title: row.title, frecency: row.frecency, isFavorite: false))
                if pages.count == limit { return pages }
            }
            if rows.count < fetch { return pages }
            fetch *= fetchGrowthFactor
        }
    }

    /// One history row the address bar's query reads.
    struct MatchRow {
        var url: String
        var title: String?
        var frecency: Double
        /// The ordered index's rowid; 0 from the first index.
        var order: Int64

        /// Reads the row by position, never by name: `url`, `title`, `frecency`, then
        /// `searchOrder` when `ordered`. Every query that feeds it selects them in that order.
        /// The values convert strictly (`Row.strictValue`): a stored value of the wrong type
        /// traps, it is never read as another.
        init(_ row: Row, ordered: Bool) {
            url = row.strictValue(at: 0)
            title = row.strictValueIfPresent(at: 1)
            frecency = row.strictValue(at: 2)
            order = ordered ? row.strictValueIfPresent(at: 3) ?? 0 : 0
        }

        /// The same columns for the lead walk's scan (`addressRows`), which reads each row as
        /// SQLite converts it.
        init(scanned row: Row) {
            url = row[0]
            title = row[1]
            frecency = row[2]
            order = (row[3] as Int64?) ?? 0
        }
    }

    /// Every row of `statement`, read while the cursor is on it (no copy of the row is made).
    static func matchRows(_ statement: Statement, arguments: StatementArguments, ordered: Bool = true) throws -> [MatchRow] {
        var rows: [MatchRow] = []
        let cursor = try Row.fetchCursor(statement, arguments: arguments)
        while let row = try cursor.next() { rows.append(MatchRow(row, ordered: ordered)) }
        return rows
    }

    /// The best `fetch` rows from the frecency-ordered index (`HistorySearchIndex`), in two
    /// walks down it: pages whose address starts with the text, then the other matches. Each walk
    /// stops at its `LIMIT`. For one word within the prefix indexes (four letters in titles and
    /// paths, eight in a host's first word), FTS5 reads its doclist lazily, so a keystroke reads
    /// about `fetch` matches whether history holds a thousand pages or half a million. The second
    /// walk runs only when the first came up short, so the rows it skips are fewer than `fetch`.
    /// What still reads doclists in full, never more than the first index read for every
    /// keystroke (docs/decisions.md, "Frecency-ordered history index"): a longer word (its
    /// terms' doclists merge first), two words with few pages in common (FTS5 steps through both
    /// lists to find them), a host's first word with a non-ASCII separator inside it, and the
    /// address-index fallback in `addressRows`.
    static func rankedRows(
        _ query: HistoryQuery, pattern: String, like: String?, fetch: Int, in db: Database
    ) throws -> [MatchRow] {
        // The lead walk finds every address that starts with the text (`LIKE` keeps only those)
        // and few others. `LIKE NULL` is NULL, so with no address prefix every match is in the
        // other walk.
        var rows: [MatchRow] = []
        if let like, let prefix = query.addressPrefix, let leadPattern = query.leadPattern {
            rows = try addressRows(prefix, pattern: leadPattern, like: like, limit: fetch, in: db)
        }
        if rows.count < fetch {
            // One letter means addresses only, which the leads hold; longer text, titles and
            // addresses.
            let (table, match) = query.matchesAddressesOnly
                ? (Schema.historyLead, query.leadPattern ?? pattern) : (Schema.historyRanked, pattern)
            rows += try walk(match, in: table, startsWithText: false, like: like, limit: fetch - rows.count, in: db)
        }
        return rows
    }

    /// Up to `limit` best pages whose address starts with `prefix` (`LIKE like`), by exact
    /// frecency. The walk down the leads (`historyLead`, in frecency order) reads at most
    /// `FixedChoices.addressWalkScan` times `limit` of them: a lead matches every page of its
    /// host's first label, so text past the label ("github.io") or punctuation the tokens drop
    /// ("github-") can skip many. When the scan runs out first, the pages that do start with
    /// the text come from the address index instead: a range of exactly those pages.
    static func addressRows(
        _ prefix: String, pattern: String, like: String, limit: Int, in db: Database
    ) throws -> [MatchRow] {
        let scan = FixedChoices.addressWalkScan * limit
        let statement = try db.cachedStatement(sql: """
            SELECT p.url, p.title, p.frecency, p.searchOrder, (p.address LIKE ? ESCAPE '\\') AS starts
            FROM \(Schema.historyLead) s CROSS JOIN \(Schema.historyPlace) p ON p.searchOrder = s.rowid
            WHERE \(Schema.historyLead) MATCH ?
            ORDER BY s.rowid LIMIT ?
            """)
        var rows: [MatchRow] = []
        var scanned = 0
        let cursor = try Row.fetchCursor(statement, arguments: [like, pattern, scan])
        while let row = try cursor.next() {
            scanned += 1
            // `starts` is the fifth column; NULL (no match) reads as false.
            guard row[4] as Bool? == true else { continue }
            rows.append(MatchRow(scanned: row))
            if rows.count == limit { break }
        }
        if rows.count == limit {
            // The window is full: the rest of its last row's quantum, as `walk` does.
            guard let last = rows.last?.order, last < Int64.max else { return byFrecency(rows) }
            let end = HistorySearchIndex.quantumEnd(last)
            if end > last {
                rows += try tailRows(pattern, in: Schema.historyLead, startsWithText: true, like: like,
                                     from: last + 1, to: end, in: db)
            }
            return Array(byFrecency(rows).prefix(limit))
        }
        // Every match read and fewer pages than wanted: that is all of them.
        if scanned < scan { return byFrecency(rows) }
        let range = try db.cachedStatement(sql: """
            SELECT url, title, frecency, searchOrder FROM \(Schema.historyPlace) INDEXED BY historyPlace_on_address
            WHERE address >= ? COLLATE NOCASE AND address < ? COLLATE NOCASE AND address LIKE ? ESCAPE '\\'
            ORDER BY frecency DESC LIMIT ?
            """)
        let (low, high) = nocaseRange(prefix)
        return try matchRows(range, arguments: [low, high, like, limit])
    }

    /// The `NOCASE` range of every text that starts with `prefix`: the prefix folded as `NOCASE`
    /// folds it (ASCII to lower case), up to its successor (its last scalar one higher), which
    /// sorts after every such text and before every other.
    static func nocaseRange(_ prefix: String) -> (String, String) {
        let folded = String(String.UnicodeScalarView(prefix.unicodeScalars.map {
            (65...90).contains($0.value) ? Unicode.Scalar($0.value + 32)! : $0
        }))
        var scalars = Array(folded.unicodeScalars)
        while let last = scalars.popLast() {
            var next = last.value + 1
            if (0xD800...0xDFFF).contains(next) { next = 0xE000 }
            // Capitals fold to lower case: past "@" the next text that is not a capital is "[".
            if (0x41...0x5A).contains(next) { next = 0x5B }
            if let scalar = Unicode.Scalar(next) {
                scalars.append(scalar)
                return (folded, String(String.UnicodeScalarView(scalars)))
            }
        }
        // Every scalar is the last one there is: nothing sorts after the prefix's texts.
        return (folded, folded + "\u{10FFFF}\u{10FFFF}")
    }

    /// Up to `limit` best rows of one walk, by exact frecency. When the window fills, the rest of
    /// its last row's quantum is read too (almost always nothing), so a page a hair more frecent
    /// that reached that quantum later is never left just outside it.
    static func walk(
        _ match: String, in table: String, startsWithText: Bool, like: String?, limit: Int, in db: Database
    ) throws -> [MatchRow] {
        var rows = try walkRows(
            match, in: table, startsWithText: startsWithText, like: like, from: .min, to: .max, limit: limit, in: db)
        guard rows.count == limit, let last = rows.last?.order, last < Int64.max else { return byFrecency(rows) }
        let end = HistorySearchIndex.quantumEnd(last)
        if end > last {
            rows += try tailRows(match, in: table, startsWithText: startsWithText, like: like, from: last + 1, to: end, in: db)
        }
        return Array(byFrecency(rows).prefix(limit))
    }

    /// The rest of a full window's last quantum: the first `FixedChoices.quantumTailScan`
    /// matches after the window, kept where the address test holds. The limit applies to the
    /// matches read, before that test, so a quantum of tied pages that fail it costs no more.
    static func tailRows(
        _ match: String, in table: String, startsWithText: Bool, like: String?, from: Int64, to: Int64, in db: Database
    ) throws -> [MatchRow] {
        let address = startsWithText ? "p.address LIKE ? ESCAPE '\\'" : "(p.address LIKE ? ESCAPE '\\') IS NOT 1"
        let statement = try db.cachedStatement(sql: """
            SELECT p.url, p.title, p.frecency, p.searchOrder
            FROM (SELECT rowid AS r FROM \(table) WHERE \(table) MATCH ? AND rowid BETWEEN ? AND ? ORDER BY rowid LIMIT ?) s
            CROSS JOIN \(Schema.historyPlace) p ON p.searchOrder = s.r
            WHERE \(address)
            """)
        return try matchRows(statement, arguments: [match, from, to, FixedChoices.quantumTailScan, like])
    }

    /// The rows of one walk down `table` (`historyRanked` or `historyLead`) with `searchOrder`
    /// in `from...to`, in index order.
    static func walkRows(
        _ match: String, in table: String, startsWithText: Bool, like: String?, from: Int64, to: Int64, limit: Int,
        in db: Database
    ) throws -> [MatchRow] {
        // CROSS JOIN keeps the index as the outer loop, so its rowid order is the result's order
        // and SQLite stops at the limit (no sort). The rowid bounds are FTS5's own range filter.
        let address = startsWithText ? "p.address LIKE ? ESCAPE '\\'" : "(p.address LIKE ? ESCAPE '\\') IS NOT 1"
        let statement = try db.cachedStatement(sql: """
            SELECT p.url, p.title, p.frecency, p.searchOrder
            FROM \(table) s CROSS JOIN \(Schema.historyPlace) p ON p.searchOrder = s.rowid
            WHERE \(table) MATCH ? AND \(address) AND s.rowid BETWEEN ? AND ?
            ORDER BY s.rowid LIMIT ?
            """)
        return try matchRows(statement, arguments: [match, like, from, to, limit])
    }

    /// `rows` by exact frecency. They come in `searchOrder` order already, which can differ only
    /// for pages less than one quantum apart.
    static func byFrecency(_ rows: [MatchRow]) -> [MatchRow] {
        rows.sorted { $0.frecency != $1.frecency ? $0.frecency > $1.frecency : $0.order < $1.order }
    }

    /// The best `fetch` rows from the first index: every match is read, then SQLite keeps the
    /// best `fetch` in one pass (a top-N sort). `LIKE NULL` is NULL for every row when there is
    /// no address prefix, so the order falls back to frecency alone.
    static func firstIndexRows(_ pattern: String, like: String?, fetch: Int, in db: Database) throws -> [MatchRow] {
        let statement = try db.cachedStatement(sql: """
            SELECT p.url, p.title, p.frecency
            FROM \(Schema.historySearch) s
            JOIN \(Schema.historyPlace) p ON p.id = s.rowid
            WHERE \(Schema.historySearch) MATCH ?
            ORDER BY (p.address LIKE ? ESCAPE '\\') DESC, p.frecency DESC
            LIMIT ?
            """)
        return try matchRows(statement, arguments: [pattern, like, fetch], ordered: false)
    }
}

extension Row {
    /// The value at `index`, converted strictly, as a copied row's subscript converts it: text
    /// reads only as text, a number only as a number. Traps on NULL and on a value of another
    /// type. For a row still on its cursor, where the plain subscripts take SQLite's own
    /// conversion (text 'abc' as the number 0); no copy of the row is made.
    func strictValue<T: DatabaseValueConvertible>(at index: Int) -> T {
        let value = databaseValue(at: index)
        guard let converted = T.fromDatabaseValue(value) else {
            fatalError("could not read \(T.self) from \(value) at column \(index)")
        }
        return converted
    }

    /// `strictValue`, with nil for NULL.
    func strictValueIfPresent<T: DatabaseValueConvertible>(at index: Int) -> T? {
        let value = databaseValue(at: index)
        if value.isNull { return nil }
        guard let converted = T.fromDatabaseValue(value) else {
            fatalError("could not read \(T.self) from \(value) at column \(index)")
        }
        return converted
    }
}

/// Typed address-bar text, shaped like the index: the scheme and `www.` people type are dropped,
/// because indexed addresses don't hold them ("https://www.swift.org/doc" searches "swift.org/doc").
struct HistoryQuery {
    let text: String
    /// The FTS5 MATCH expression, or nil when the text has nothing to search for.
    let pattern: String?
    /// The text as the start of an address, or nil when it can't be one (it has spaces).
    let addressPrefix: String?
    /// The MATCH expression on the leads (`HistorySearchIndex.lead`) for addresses that start
    /// with the text, or nil without an `addressPrefix`. Every address `LIKE addressPrefix%`
    /// matches it.
    let leadPattern: String?
    /// One letter: `pattern` matches addresses only, and the ordered index reads it from the
    /// leads (`leadPattern` selects the same pages).
    let matchesAddressesOnly: Bool
    /// The text as adaptive history stores it: lowercased, without scheme or `www.`.
    let inputKey: String

    init(_ typed: String) {
        // Control characters (NUL ends an FTS5 string early) become spaces.
        var text = String(String.UnicodeScalarView(typed.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) ? " " : $0
        })).trimmingCharacters(in: .whitespacesAndNewlines)
        for scheme in ["https://", "http://"] {
            if let range = text.range(of: scheme, options: [.anchored, .caseInsensitive]) {
                text.removeSubrange(range)
                break
            }
        }
        if let range = text.range(of: "www.", options: [.anchored, .caseInsensitive]) {
            text.removeSubrange(range)
        }
        self.text = text
        addressPrefix = text.isEmpty || text.contains(where: \.isWhitespace) ? nil : text
        inputKey = text.lowercased()
        // Each typed word becomes a quoted prefix phrase, `"github.com/ap"*`, which FTS5 always
        // parses (no syntax errors from user text) and which matches the word's tokens in order.
        // Built by hand: user text is quoted, so nothing needs validating against a database.
        let words = text.split(whereSeparator: \.isWhitespace)
            .filter { $0.contains { $0.isLetter || $0.isNumber } }
            .map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"*" }
        if words.isEmpty {
            pattern = nil
        } else if text.count < FixedChoices.minTitleSearchLength {
            // Too short to mean a word in a title: match only addresses that start with it. This
            // also keeps the first keystroke, the query with the most matches, cheap.
            pattern = "address : ^ " + words[0]
        } else {
            pattern = words.joined(separator: " ")
        }
        // The ordered index reads addresses that start with the text from the leads
        // (`HistorySearchIndex.lead`): only first labels, so an anchored walk never reads the
        // postings of words in titles and paths. With no spaces there is one word, the text.
        let (lead, isWhole) = HistorySearchIndex.lead(ofText: text)
        if addressPrefix == nil || words.count != 1 || !lead.contains(where: { $0.isLetter || $0.isNumber }) {
            leadPattern = nil
        } else {
            // A whole lead is a prefix of the address's lead; otherwise the text names the whole
            // lead and goes on past it, which `LIKE` checks.
            let phrase = "\"" + lead.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            leadPattern = "^ " + phrase + (isWhole ? "*" : "")
        }
        matchesAddressesOnly = text.count < FixedChoices.minTitleSearchLength
    }

    /// Escapes `LIKE` wildcards for use with `ESCAPE '\'`.
    static func escapeLike(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }
}

