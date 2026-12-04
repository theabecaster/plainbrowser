import BrowserCore
import Foundation
import PlainSQLite
@testable import Storage
import Testing

/// Time against size for the address bar's query and the tab session's launch read, with SQLite's
/// query plan for every statement the keystroke runs (docs/research/perf-pass-3.md, "Complexity"
/// and "Bounded suggestion query"). Slow to seed (half a million pages), so it runs only with
/// `PLAIN_CURVES=1`: `PLAIN_CURVES=1 swift test --filter ComplexityCurveTests`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["PLAIN_CURVES"] == "1"))
struct ComplexityCurveTests {
    /// 500k is five times `FixedChoices.historyMaxPlaces`: past any real history, to show the shape.
    static let historySizes = [1_000, 10_000, 100_000, 500_000]
    static let tabSizes = [10, 100, 1_000]

    /// The keystrokes measured, by length: common and rare words of the seed's vocabulary.
    static let groups: [(String, [String])] = [
        ("1 letter", ["g", "s", "n", "y", "w", "a", "m", "d"]),
        ("2 letters", ["gi", "sw", "ne", "yo", "ap", "wi", "mu", "do"]),
        ("3 letters", ["git", "swi", "new", "you", "app", "wik", "mus", "doc"]),
        ("4 letters", ["gith", "swif", "news", "yout", "appl", "wiki", "musi", "docs"]),
        ("5 letters", ["githu", "swift", "youtu", "apple", "wikip", "music", "devel", "tutor"]),
        ("6 letters", ["github", "youtub", "wikipe", "develo", "tutori", "review", "weathe", "recipe"]),
        ("2 words", ["swift ui", "apple developer", "docs swift", "youtube music"]),
    ]

    /// Each size seeded the same way as `OmniboxPerformanceTests`, with the first index built
    /// beside the ordered one, so both answer the same keystrokes on the same file: A (first
    /// index) and B (ordered) alternate query by query, and each round swaps which goes first,
    /// so load on the host drifts over both. Times are the whole `addressBarCandidates` call, the
    /// keystroke's database work.
    @Test func addressBarQueryAgainstHistorySize() async throws {
        var lines: [String] = []
        for size in Self.historySizes {
            let folder = FileManager.default.temporaryDirectory.appending(path: "plain-curve-\(UUID())")
            defer { try? FileManager.default.removeItem(at: folder) }
            let database = try await AppDatabase.open(at: folder.appending(path: "Plain.sqlite"))
            var generator = SeededGenerator(seed: 42)
            let vocabulary = OmniboxPerformanceTests.vocabulary(using: &generator)
            let seedStart = ContinuousClock.now
            try await OmniboxPerformanceTests.seed(database, pages: size, vocabulary: vocabulary, using: &generator)
            let seedTime = ContinuousClock.now - seedStart
            let orderedBytes = try await Self.fileBytes(database)
            try await SearchIndexTests.addFirstIndex(to: database)
            let bothBytes = try await Self.fileBytes(database)
            for index in 0..<20 {
                try await database.addFavorite(url: URL(string: "https://\(vocabulary[index]).com/")!, title: vocabulary[index + 20])
            }
            lines.append("pages \(size): seeded with the ordered index in \(OmniboxPerformanceTests.ms(seedTime)); file \(orderedBytes / 1_000_000) MB, first index adds \((bothBytes - orderedBytes) / 1_000_000) MB")
            func run(_ query: String, firstIndex: Bool) async throws -> Duration {
                if firstIndex { database.historyIndex.readFirstIndex() } else { database.historyIndex.readOrderedIndex() }
                let start = ContinuousClock.now
                _ = try await database.addressBarCandidates(for: query)
                return ContinuousClock.now - start
            }
            // Warm both: page cache and statement cache, as the app is after its first keystroke.
            for (_, queries) in Self.groups {
                for query in queries {
                    _ = try await run(query, firstIndex: true)
                    _ = try await run(query, firstIndex: false)
                }
            }
            for (name, queries) in Self.groups {
                var first: [Duration] = [], ordered: [Duration] = []
                for round in 0..<6 {
                    for query in queries {
                        if round.isMultiple(of: 2) {
                            first.append(try await run(query, firstIndex: true))
                            ordered.append(try await run(query, firstIndex: false))
                        } else {
                            ordered.append(try await run(query, firstIndex: false))
                            first.append(try await run(query, firstIndex: true))
                        }
                    }
                }
                // What each reads: every FTS match (the first index) against at most two short
                // walks down the ordered index.
                var matches = 0
                for query in queries {
                    guard let pattern = HistoryQuery(query).pattern else { continue }
                    matches += try await database.writer.read { db in
                        try Int.fetchOne(db, sql: "SELECT count(*) FROM \(Schema.historySearch) WHERE \(Schema.historySearch) MATCH ?", arguments: [pattern]) ?? 0
                    }
                }
                lines.append("  \(name): first index \(Self.summary(first)), ordered \(Self.summary(ordered)) (first index visits avg \(matches / queries.count) matches)")
            }
            database.historyIndex.readOrderedIndex()
            if size == 100_000 || size == Self.historySizes.last {
                let plans = try await database.writer.read { db in try Self.plans(in: db) }
                lines.append(contentsOf: plans.map { "  " + $0 })
            }
            // Each size as it finishes, so a long run shows its progress.
            print("[perf] address bar query vs history size:\n  " + lines.joined(separator: "\n  "))
            lines = []
        }
    }

    static func summary(_ samples: [Duration]) -> String {
        let sorted = samples.sorted()
        return "p50 \(OmniboxPerformanceTests.ms(sorted[sorted.count / 2])) p95 \(OmniboxPerformanceTests.ms(sorted[Int(Double(sorted.count - 1) * 0.95)]))"
    }

    static func fileBytes(_ database: AppDatabase) async throws -> Int {
        try await database.writer.writeWithoutTransaction { db in
            _ = try? db.checkpoint(.truncate)
            let pages = try Int.fetchOne(db, sql: "PRAGMA page_count") ?? 0
            let free = try Int.fetchOne(db, sql: "PRAGMA freelist_count") ?? 0
            let size = try Int.fetchOne(db, sql: "PRAGMA page_size") ?? 0
            return (pages - free) * size
        }
    }

    /// The ordered index's two walks (`AppDatabase.rankedRows`): addresses that start with the
    /// text, then the other matches.
    static func rankedPlans(in db: Database) throws -> [[String]] {
        // As `AppDatabase.addressRows` and `AppDatabase.walkRows` write them.
        let starts = """
            SELECT p.url, p.title, p.frecency, p.searchOrder, (p.address LIKE ? ESCAPE '\\') AS starts
            FROM \(Schema.historyLead) s CROSS JOIN \(Schema.historyPlace) p ON p.searchOrder = s.rowid
            WHERE \(Schema.historyLead) MATCH ?
            ORDER BY s.rowid LIMIT ?
            """
        let others = """
            SELECT p.url, p.title, p.frecency, p.searchOrder
            FROM \(Schema.historyRanked) s CROSS JOIN \(Schema.historyPlace) p ON p.searchOrder = s.rowid
            WHERE \(Schema.historyRanked) MATCH ? AND (p.address LIKE ? ESCAPE '\\') IS NOT 1 AND s.rowid BETWEEN ? AND ?
            ORDER BY s.rowid LIMIT ?
            """
        return try [
            plan(starts, ["swi%", "^ \"swi\"*", 64], in: db),
            plan(others, ["\"swi\"*", "swi%", Int64.min, Int64.max, 8], in: db),
        ]
    }

    /// The address index's range, for text whose address walk keeps few of the matches it reads.
    static func addressRangePlan(in db: Database) throws -> [String] {
        try plan("""
            SELECT url, title, frecency, searchOrder FROM \(Schema.historyPlace) INDEXED BY historyPlace_on_address
            WHERE address >= ? COLLATE NOCASE AND address < ? COLLATE NOCASE AND address LIKE ? ESCAPE '\\'
            ORDER BY frecency DESC LIMIT ?
            """, ["github.com/a-", "github.com/a-\u{10FFFF}", "github.com/a-%", 8], in: db)
    }

    static func plan(_ sql: String, _ arguments: StatementArguments, in db: Database) throws -> [String] {
        try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: arguments).map { $0["detail"] as String? ?? "" }
    }

    /// The query plan of each statement a keystroke runs, on the seeded database, with the first
    /// index's history statement for comparison.
    static func plans(in db: Database) throws -> [String] {
        let statements: [(String, String, StatementArguments)] = [
            ("history, first index", """
                SELECT p.url, p.title, p.frecency FROM \(Schema.historySearch) s JOIN \(Schema.historyPlace) p ON p.id = s.rowid
                WHERE \(Schema.historySearch) MATCH ? ORDER BY (p.address LIKE ? ESCAPE '\\') DESC, p.frecency DESC LIMIT ?
                """, ["\"swi\"*", "swi%", 8]),
            ("site", """
                SELECT url, title, frecency FROM \(Schema.historyPlace) INDEXED BY historyPlace_sites
                WHERE address >= ? AND address < ? AND instr(address, '/') = 0 AND instr(address, '?') = 0
                ORDER BY frecency DESC LIMIT 1
                """, ["swi", "swi\u{10FFFF}"]),
            ("input history", """
                SELECT i.url, max(i.useCount) AS use, p.title, p.frecency FROM \(Schema.inputHistory) i
                LEFT JOIN \(Schema.historyPlace) p ON p.url = i.url
                WHERE i.input >= ? AND i.input < ? GROUP BY i.url ORDER BY use DESC LIMIT ?
                """, ["sw", "sw\u{10FFFF}", 8]),
        ]
        var out: [String] = []
        for (name, sql, arguments) in statements {
            out.append("plan \(name): " + (try plan(sql, arguments, in: db)).joined(separator: " | "))
        }
        let ranked = try rankedPlans(in: db)
        out.append("plan history, ordered, address walk: " + ranked[0].joined(separator: " | "))
        out.append("plan history, ordered, other walk: " + ranked[1].joined(separator: " | "))
        out.append("plan history, address range (punctuation fallback): " + (try addressRangePlan(in: db)).joined(separator: " | "))
        return out
    }

    /// The launch read and the main thread's build of `TabStore` against the open tabs.
    @MainActor
    @Test func tabSessionAgainstTabCount() async throws {
        var lines: [String] = []
        for count in Self.tabSizes {
            let folder = FileManager.default.temporaryDirectory.appending(path: "plain-curve-tabs-\(UUID())")
            defer { try? FileManager.default.removeItem(at: folder) }
            let path = folder.appending(path: "Plain.sqlite")
            let seeded = try await AppDatabase.open(at: path)
            let window = WindowID()
            let base = Date(timeIntervalSinceReferenceDate: 800_000_000)
            let open = (0..<count).map { index in
                TabEntry(url: URL(string: "https://site\(index % 50).example/page/\(index)")!, title: "Page \(index)", createdAt: base,
                         thumbnail: TabThumbnail(fileName: "\(index).jpg", revision: 1))
            }
            let session = TabSession(windows: [WindowSession(id: window, tabIDs: open.map(\.id), panes: [open[0].id], focusedPane: 0)], tabs: open)
            try await seeded.writer.write { db in
                _ = try TabSessionWriter.apply([.session(session)], written: nil, archiveLimit: 1_000, in: db.grdb) // BRIDGE
            }
            var reads: [Duration] = []
            var builds: [Duration] = []
            var closes: [Duration] = []
            for _ in 0..<15 {
                let database = try await AppDatabase.open(at: path)
                let start = ContinuousClock.now
                let loaded = try await database.loadTabSession()
                reads.append(ContinuousClock.now - start)
                let buildStart = ContinuousClock.now
                // A sink that drops the changes: the session snapshot each change builds is the
                // production cost, the write is not this test's.
                let store = TabStore(session: loaded, persistence: DroppingPersistence())
                _ = store.selectedTabID(in: store.windows[0].id)
                builds.append(ContinuousClock.now - buildStart)
                // Closing every other tab one by one: each close is O(tabs) in the lists.
                let ids = store.windows[0].tabIDs.enumerated().filter { $0.offset.isMultiple(of: 2) }.map(\.element)
                let closeStart = ContinuousClock.now
                for id in ids { store.close(id) }
                closes.append(ContinuousClock.now - closeStart)
            }
            func median(_ values: [Duration]) -> String { TabSessionPerformanceTests.ms(values.sorted()[values.count / 2]) }
            lines.append("tabs \(count): read \(median(reads)) ms, TabStore build \(median(builds)) ms, \(count / 2) closes \(median(closes)) ms")
        }
        print("[perf] tab session vs open tabs:\n  " + lines.joined(separator: "\n  "))
    }
}

/// Takes every change and keeps none.
private struct DroppingPersistence: TabPersistence {
    func enqueue(_ change: TabChange) {}
    func flush() async {}
}
