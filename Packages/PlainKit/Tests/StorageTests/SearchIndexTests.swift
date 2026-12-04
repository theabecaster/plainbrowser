import BrowserCore
import Foundation
import GRDB
@testable import Storage
import Testing

/// The frecency-ordered history index (`HistorySearchIndex`): the same results as the first index
/// on a large random history, a bounded plan, the triggers that keep it current, and the move of
/// an existing history into it.
@Suite(.serialized) struct SearchIndexTests {
    /// Builds the first index (`historySearch`, as migration v2 made it) over what `database`
    /// holds, so both indexes can answer the same queries.
    static func addFirstIndex(to database: AppDatabase) async throws {
        try await database.grdbWriter.write { db in
            try db.create(virtualTable: Schema.historySearch, using: FTS5()) { t in
                t.synchronize(withTable: Schema.historyPlace)
                t.tokenizer = .unicode61(diacritics: .remove)
                t.prefixes = [1, 2]
                t.column("title")
                t.column("address")
            }
        }
    }

    /// Every prefix, one to six letters, of common and rare words, two-word queries, hosts with
    /// a dot and a path, capitals, and text with no match.
    static func queries(_ vocabulary: [String], using generator: inout SeededGenerator) -> [String] {
        var words = Array(vocabulary.prefix(30))
        for _ in 0..<30 { words.append(vocabulary[Int.random(in: 30..<vocabulary.count, using: &generator)]) }
        var queries: [String] = []
        for word in words {
            for length in 1...min(6, word.count) { queries.append(String(word.prefix(length))) }
        }
        for _ in 0..<40 {
            let first = vocabulary[Int.random(in: 0..<300, using: &generator)]
            let second = vocabulary[Int.random(in: 0..<300, using: &generator)]
            queries.append(first + " " + String(second.prefix(Int.random(in: 1...second.count, using: &generator))))
        }
        queries += ["github.co", "github.com/", "github.com/swift", "GitHub", "SWI", "https://www.git", "www.you", "zzzz", "q", "0"]
        return queries
    }

    @Test func orderedIndexGivesTheFirstIndexsResults() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-ranked-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try await AppDatabase.open(at: folder.appending(path: "Plain.sqlite"))
        var generator = SeededGenerator(seed: 7)
        let vocabulary = OmniboxPerformanceTests.vocabulary(using: &generator)
        try await OmniboxPerformanceTests.seed(database, pages: 20_000, vocabulary: vocabulary, using: &generator)
        try await Self.addFirstIndex(to: database)

        let queries = Self.queries(vocabulary, using: &generator)
        let (differences, matched) = try await database.grdbWriter.read { db in
            var differences: [String] = []
            var matched = 0
            for query in queries {
                for limit in [4, 16] {
                    let first = try AppDatabase.historyMatches(HistoryQuery(query), limit: limit, firstIndex: true, in: db)
                    let ranked = try AppDatabase.historyMatches(HistoryQuery(query), limit: limit, in: db)
                    if !first.isEmpty { matched += 1 }
                    if first.map(\.url) != ranked.map(\.url) {
                        differences.append("\(query) (\(limit)): \(first.map(\.url.absoluteString)) vs \(ranked.map(\.url.absoluteString))")
                    }
                }
            }
            return (differences, matched)
        }
        #expect(differences.isEmpty, "\(differences.prefix(5))")
        // The comparison means something only if most queries find pages.
        #expect(matched > queries.count)
    }

    @Test func plansWalkTheIndexInOrderWithoutSorting() async throws {
        let database = try AppDatabase.inMemory()
        let plans = try await database.grdbWriter.read { db in try ComplexityCurveTests.rankedPlans(in: db) }
        for plan in plans {
            #expect(plan.first?.contains("SCAN s VIRTUAL TABLE") == true, "\(plan)")
            #expect(plan.contains { $0.contains("historyPlace_on_searchOrder") }, "\(plan)")
            #expect(!plan.contains { $0.contains("TEMP B-TREE") }, "\(plan)")
        }
        let range = try await database.grdbWriter.read { db in try ComplexityCurveTests.addressRangePlan(in: db) }
        #expect(range.contains { $0.contains("historyPlace_on_address") }, "\(range)")
    }

    /// Pages less than one quantum apart, the more frecent one placed last in it: a window that
    /// ends inside the quantum still finds it, as the first index does.
    @Test func pagesInOneQuantumRankByExactFrecency() async throws {
        let database = try AppDatabase.inMemory()
        try await Self.addFirstIndex(to: database)
        try await database.grdbWriter.write { db in
            for (index, frecency) in [230.0, 230.0, 230.000000001].enumerated() {
                try db.execute(sql: """
                    INSERT INTO historyPlace (url, address, title, visitCount, lastVisitedAt, frecency)
                    VALUES (?, ?, 'Same', 1, ?, ?)
                    """, arguments: ["https://same\(index).example/", "same\(index).example", t0, frecency])
            }
        }
        try await database.grdbWriter.read { db in
            for text in ["same", "s"] {
                let first = try AppDatabase.historyMatches(HistoryQuery(text), limit: 1, firstIndex: true, in: db)
                let ranked = try AppDatabase.historyMatches(HistoryQuery(text), limit: 1, in: db)
                #expect(first.map(\.url.absoluteString) == ["https://same2.example/"])
                #expect(ranked.map(\.url) == first.map(\.url), "\(text)")
            }
        }
    }

    /// Many pages with words that start with "g" in their paths and titles, one address that
    /// starts with it: the walks read leads, so they find it without reading the other pages'
    /// postings, and agree with the first index.
    @Test func lettersInsideAddressesAndTitlesAreNotAddressStarts() async throws {
        let database = try AppDatabase.inMemory()
        try await Self.addFirstIndex(to: database)
        var changes: [HistoryChange] = (0..<2_000).map { .visit(visit("https://example.com/github/\($0)", "Git \($0)", at: Double($0))) }
        changes.append(.visit(visit("https://gitlab.com/", "GitLab", at: -86_400)))
        changes.append(.visit(visit("https://my-site.example/", "Mine", at: -86_400)))
        // A first label with no ASCII letter (its lead is the whole address), and a combining
        // mark right after a dot.
        changes.append(.visit(visit("https://%E2%80%94.foo@example.com/", "Dash", at: -86_400)))
        changes.append(.visit(visit("https://foo.%CC%81bar@example.com/", "Mark", at: -86_400)))
        changes.append(.visit(visit("https://xn--r8jz45g.jp/", "Japan", at: -86_400)))
        try await database.apply(changes)
        try await database.grdbWriter.read { db in
            for text in ["g", "gi", "git", "gitl", "gitlab.c", "e", "exa", "example.com/g", "m", "my-s", "my-site.e", "site", "G",
                         "f", "fo", "—", "—.f", "foo.\u{0301}bar", "foo.\u{0301}", "x", "xn--r"] {
                let first = try AppDatabase.historyMatches(HistoryQuery(text), limit: 4, firstIndex: true, in: db)
                let ranked = try AppDatabase.historyMatches(HistoryQuery(text), limit: 4, in: db)
                #expect(ranked.map(\.url) == first.map(\.url), "\(text)")
            }
            #expect(try AppDatabase.historyMatches(HistoryQuery("g"), limit: 4, in: db).map(\.url.absoluteString) == ["https://gitlab.com/"])
        }
    }

    /// "github.com/a-": the `^` phrase drops the dash, so every github.com/a… page matches it
    /// and fails `LIKE`. The walk gives up after its scan and reads the address index, which
    /// finds the one page that does start with the text.
    @Test func punctuationTheIndexDropsFallsBackToTheAddressIndex() async throws {
        let database = try AppDatabase.inMemory()
        try await Self.addFirstIndex(to: database)
        var changes: [HistoryChange] = (0..<2_000).map { .visit(visit("https://github.com/apple/\($0)", "Repo \($0)", at: Double($0))) }
        changes.append(.visit(visit("https://github.com/a-team", "The A-Team", at: -86_400)))
        // The last scalar there is right after the text: still inside the address range.
        changes.append(.visit(visit("https://github.com/a-%F4%8F%BF%BF", "Edge", at: -2 * 86_400)))
        try await database.apply(changes)
        try await database.grdbWriter.read { db in
            for text in ["github.com/a-", "github.com/a-t", "github.com/A-", "github.com/a", "github.com/apple/19", "github.com/a@", "github.com/A_"] {
                let first = try AppDatabase.historyMatches(HistoryQuery(text), limit: 4, firstIndex: true, in: db)
                let ranked = try AppDatabase.historyMatches(HistoryQuery(text), limit: 4, in: db)
                #expect(ranked.map(\.url) == first.map(\.url), "\(text)")
            }
            let found = try AppDatabase.historyMatches(HistoryQuery("github.com/a-"), limit: 4, in: db)
            #expect(found.prefix(2).map(\.url.absoluteString) == ["https://github.com/a-team", "https://github.com/a-%F4%8F%BF%BF"])
        }
    }

    /// Visits, titles, deletes and clears in a random order; after each step the index holds
    /// exactly the pages, each under its current title.
    @Test func triggersKeepTheIndexCurrent() async throws {
        let database = try AppDatabase.inMemory()
        var generator = SeededGenerator(seed: 11)
        let hosts = (0..<40).map { "site\($0).example" }
        for step in 0..<300 {
            let url = URL(string: "https://\(hosts[Int.random(in: 0..<hosts.count, using: &generator)])/p\(Int.random(in: 0..<5, using: &generator))")!
            let offset = TimeInterval(step * 60)
            switch Int.random(in: 0..<10, using: &generator) {
            case 0: try await database.deleteHistory(for: url)
            case 1: try await database.apply([.title("Title \(step)", url: url)])
            case 2 where step.isMultiple(of: 7): try await database.clearHistory(since: t0.addingTimeInterval(offset - 600))
            default:
                let kind: VisitKind = Bool.random(using: &generator) ? .typed : .link
                try await database.apply([.visit(HistoryVisit(url: url, title: "Page \(step)", visitedAt: t0.addingTimeInterval(offset), kind: kind))])
            }
        }
        try await database.grdbWriter.write { db in
            try db.execute(sql: "INSERT INTO historyRanked(historyRanked, rank) VALUES ('integrity-check', 1)")
            let places = try Row.fetchAll(db, sql: "SELECT title, frecency, searchOrder FROM historyPlace ORDER BY searchOrder")
            #expect(places.allSatisfy { ($0["searchOrder"] as Int64?) != nil })
            // `searchOrder` order is frecency order.
            let frecencies = places.map { $0["frecency"] as Double }
            #expect(zip(frecencies, frecencies.dropFirst()).allSatisfy { $0 >= $1 })
            let indexed = try Int.fetchOne(db, sql: "SELECT count(*) FROM historyRanked") ?? -1
            #expect(indexed == places.count)
            for place in places {
                guard let title = place["title"] as String? else { continue }
                let found = try Int.fetchOne(db, sql: """
                    SELECT count(*) FROM historyRanked WHERE historyRanked MATCH ? AND rowid = ?
                    """, arguments: ["title : \"\(title)\"", place["searchOrder"] as Int64]) ?? 0
                #expect(found == 1, "\(title)")
            }
        }
    }

    @Test func pagesWithTheSameFrecencyGetTheirOwnPlaces() async throws {
        let database = try AppDatabase.inMemory()
        // One visit each at the same moment: the same frecency key.
        try await database.apply((0..<50).map { .visit(visit("https://same\($0).example/", "Same \($0)")) })
        let orders = try await database.grdbWriter.read { db in
            try Int64.fetchAll(db, sql: "SELECT searchOrder FROM historyPlace ORDER BY id")
        }
        #expect(Set(orders).count == 50)
        #expect(orders == orders.sorted())
        #expect(try await database.searchHistory("same", limit: 50).count == 50)
    }

    @Test func aStaleKeystrokesReadIsCancelled() async throws {
        let database = try AppDatabase.inMemory()
        try await database.record(visit("https://github.com/", "GitHub"))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await database.addressBarCandidates(for: "g")
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    // MARK: Moving an existing history in

    /// A database as the last release left it (migrations up to v11), with `pages` pages, each
    /// visited once.
    static func releasedDatabase(at path: URL, pages: Int) async throws {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        let pool = try DatabasePool(path: path.path)
        try AppDatabase.grdbMigrator.migrate(pool, upTo: "v11.sitePageAppearance")
        try await pool.write { db in
            for index in 0..<pages {
                let url = URL(string: "https://site\(index % 300).example/page/\(index)")!
                let date = t0.addingTimeInterval(-Double(index) * 977)
                var visit = HistoryVisit(url: url, title: "Page \(index) about topic\(index % 17)", visitedAt: date)
                try visit.insert(db)
                try HistoryPlace.recordVisit(url: url, title: "Page \(index) about topic\(index % 17)", at: date, in: db)
            }
        }
        try pool.close()
    }

    static let movingQueries = ["s", "si", "site1", "site12.example/page", "page", "topic3", "page 12", "topic1 page", "zz"]

    static func answers(_ database: AppDatabase) async throws -> [[String]] {
        var answers: [[String]] = []
        for query in movingQueries {
            answers.append(try await database.addressBarCandidates(for: query, historyLimit: 8).history.map(\.url.absoluteString))
        }
        answers.append(try await database.visits(matching: "topic3", limit: 20).map(\.url.absoluteString))
        return answers
    }

    @Test func aLargeHistoryMovesInTheBackgroundAndResumes() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-move-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "Plain.sqlite")
        try await Self.releasedDatabase(at: path, pages: FixedChoices.searchIndexInlineLimit + 1_000)

        // Opening migrates at once and leaves the pages to move: the first index still answers.
        var database = try await AppDatabase.openWithoutBackgroundWork(at: path)
        #expect(database.historyIndex.isMoving)
        let before = try await Self.answers(database)
        #expect(before.filter { !$0.isEmpty }.count >= 7)

        // One batch, then the app quits.
        _ = try await database.grdbWriter.write { db in try HistorySearchIndex.assignOrder(limit: 700, in: db) }
        // A visit to a page not moved yet moves it; a moved page's new title is what it is found by.
        let unmoved = try await database.grdbWriter.read { db in
            try String.fetchOne(db, sql: "SELECT url FROM historyPlace WHERE searchOrder IS NULL ORDER BY id DESC LIMIT 1")
        }
        try await database.apply([.visit(HistoryVisit(url: URL(string: unmoved!)!, title: nil, visitedAt: t0.addingTimeInterval(-10)))])
        try await database.apply([.title("Renamed zebra", url: URL(string: "https://site0.example/page/0")!)])
        let afterWrites = try await Self.answers(database)

        // The next launch carries on where the last one stopped.
        database = try await AppDatabase.openWithoutBackgroundWork(at: path)
        #expect(database.historyIndex.isMoving)
        #expect(try await Self.answers(database) == afterWrites)
        let left = try await database.grdbWriter.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM historyPlace WHERE searchOrder IS NULL") ?? 0
        }
        #expect(left == FixedChoices.searchIndexInlineLimit + 1_000 - 701)

        try await database.moveHistoryIntoOrderedIndex(batch: 400)
        #expect(!database.historyIndex.isMoving)
        #expect(try await Self.answers(database) == afterWrites)
        #expect(try await database.searchHistory("zebra").map(\.url.absoluteString) == ["https://site0.example/page/0"])
        try await database.grdbWriter.write { db in
            #expect(try !db.tableExists(Schema.historySearch))
            let triggers = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'trigger' AND sql LIKE '%historySearch%'")
            #expect(triggers.isEmpty)
            try db.execute(sql: "INSERT INTO historyRanked(historyRanked, rank) VALUES ('integrity-check', 1)")
        }
        // Nothing left: opening again finds the move done.
        let reopened = try await AppDatabase.openWithoutBackgroundWork(at: path)
        #expect(!reopened.historyIndex.isMoving)
    }

    @Test func aSmallHistoryMovesInsideTheMigration() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-move-small-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "Plain.sqlite")
        try await Self.releasedDatabase(at: path, pages: 300)
        let pool = try DatabasePool(path: path.path)
        let before = try await pool.read { db in try Self.firstIndexAnswers(db) }
        try pool.close()

        let database = try await AppDatabase.open(at: path)
        #expect(!database.historyIndex.isMoving)
        let after = try await database.grdbWriter.read { db in
            try Self.movingQueries.map { try AppDatabase.historyMatches(HistoryQuery($0), limit: 8, in: db).map(\.url.absoluteString) }
        }
        #expect(after == before)
        #expect(before.filter { !$0.isEmpty }.count >= 7)
        try await database.grdbWriter.write { db in
            #expect(try !db.tableExists(Schema.historySearch))
            try db.execute(sql: "INSERT INTO historyRanked(historyRanked, rank) VALUES ('integrity-check', 1)")
        }
    }

    static func firstIndexAnswers(_ db: Database) throws -> [[String]] {
        try movingQueries.map { try AppDatabase.historyMatches(HistoryQuery($0), limit: 8, firstIndex: true, in: db).map(\.url.absoluteString) }
    }
}
