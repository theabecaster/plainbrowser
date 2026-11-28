import BrowserCore
import Foundation
import GRDB
@testable import Storage
import Testing

/// Pins the address bar's history results for one fixed history, as the FTS query ranked them
/// before the frecency-ordered index (docs/research/perf-pass-3.md, "Bounded suggestion query").
/// Every expectation here was read from the old query, which still runs here on the first
/// index; the new one must give the same pages in the same order. Addresses that start with the typed text come first, then frecency; typed
/// visits weigh more than links; titles match word by word; deleted and cleared history is gone.
///
/// Private tabs never reach this layer: the shell records no visit for them
/// (`BrowserViewController.recordsHistory`), so there is nothing here for a query to leave out.
@Suite struct SuggestionRankingTests {
    static let day: TimeInterval = 86_400

    /// The history every test reads. Scores are `Frecency.score` at `t0` (typed visits weigh 4):
    /// github.com/apple/swift 5.86, typed.example 3.91, news 3.82, swift.org 3.73,
    /// github.com 3.18, developer.apple.com 3.00, linked.example 1.95, swiftpackageindex 1.78,
    /// forums.swift.org 1.25, gist 1.00, café 0.98, wikipedia 0.79.
    ///
    /// `firstIndex` builds the first index too and reads it, through the query as it was before
    /// (`AppDatabase.firstIndexRows`): every test runs on both, so the expectations hold for the
    /// old query and the new one alike.
    static func fixture(firstIndex: Bool) async throws -> AppDatabase {
        let database = try AppDatabase.inMemory()
        if firstIndex {
            try await SearchIndexTests.addFirstIndex(to: database)
            database.historyIndex.readFirstIndex()
        }
        var changes: [HistoryChange] = []
        func add(_ url: String, _ title: String, visits: Int, daysAgo: Double, kind: VisitKind = .link) {
            for _ in 0..<visits {
                changes.append(.visit(HistoryVisit(
                    url: URL(string: url)!, title: title, visitedAt: t0.addingTimeInterval(-daysAgo * day), kind: kind)))
            }
        }
        add("https://github.com/", "GitHub", visits: 2, daysAgo: 40, kind: .typed)
        add("https://github.com/apple/swift", "apple/swift: The Swift Programming Language", visits: 6, daysAgo: 1)
        add("https://gist.github.com/me/notes", "Notes", visits: 1, daysAgo: 0)
        add("https://news.ycombinator.com/", "Hacker News", visits: 4, daysAgo: 2)
        add("https://developer.apple.com/documentation/swiftui", "SwiftUI | Apple Developer Documentation", visits: 3, daysAgo: 0)
        add("https://www.swift.org/", "Swift.org", visits: 1, daysAgo: 3, kind: .typed)
        add("https://swiftpackageindex.com/", "Swift Package Index", visits: 2, daysAgo: 5)
        add("https://en.wikipedia.org/wiki/Swift_(programming_language)", "Swift (programming language) - Wikipedia", visits: 1, daysAgo: 10)
        add("https://forums.swift.org/", "Swift Forums", visits: 5, daysAgo: 60)
        add("https://example.org/caf%C3%A9", "Café Crème", visits: 1, daysAgo: 1)
        // The same title, one typed once, the other linked twice: the typed one weighs more.
        add("https://typed.example/recipes", "Recipe Box", visits: 1, daysAgo: 1, kind: .typed)
        add("https://linked.example/recipes", "Recipe Box", visits: 2, daysAgo: 1)
        // A variant of the linked page (http): one page, never two rows.
        add("http://linked.example/recipes", "Recipe Box", visits: 1, daysAgo: 1)
        // Deleted: many visits, then removed.
        add("https://github.com/deleted", "GitHub Deleted", visits: 20, daysAgo: 0)
        // Cleared: visited only in the cleared hour.
        changes.append(.visit(HistoryVisit(
            url: URL(string: "https://github.blog/")!, title: "The GitHub Blog", visitedAt: t0.addingTimeInterval(3_600))))
        // Partly cleared: thirty visits in the cleared hour would make gist the best page; once
        // cleared, its frecency is rebuilt from its one older visit.
        for _ in 0..<30 {
            changes.append(.visit(HistoryVisit(
                url: URL(string: "https://gist.github.com/me/notes")!, title: "Notes", visitedAt: t0.addingTimeInterval(3_600))))
        }
        try await database.apply(changes)
        try await database.deleteHistory(for: URL(string: "https://github.com/deleted")!)
        try await database.clearHistory(since: t0.addingTimeInterval(1_800))
        return database
    }

    /// The history rows for `text`, in the order the query returns them.
    static func history(_ database: AppDatabase, _ text: String, limit: Int = FixedChoices.maxPageSuggestions) async throws -> [String] {
        try await database.addressBarCandidates(for: text, historyLimit: limit).history.map(\.url.absoluteString)
    }

    /// The first row the address bar shows for `text`, from history alone.
    static func topHit(_ database: AppDatabase, _ text: String) async throws -> String? {
        let candidates = try await database.addressBarCandidates(for: text)
        let merged = AddressBarSuggestions.merge(query: text, history: candidates.history, favorites: [], searches: [])
        guard case .page(let url, _, _, _) = merged.first else { return nil }
        return url.absoluteString
    }

    @Test(arguments: [false, true]) func oneLetterMatchesAddressesThatStartWithIt(firstIndex: Bool) async throws {
        let database = try await Self.fixture(firstIndex: firstIndex)
        // Only addresses: "g" is no title word. Frecency orders them; the cleared gist visits
        // and the deleted page are gone.
        #expect(try await Self.history(database, "g") == [
            "https://github.com/apple/swift", "https://github.com/", "https://gist.github.com/me/notes",
        ])
        #expect(try await Self.topHit(database, "g") == "https://github.com/")
    }

    @Test(arguments: [false, true]) func addressesThatStartWithTheTextComeBeforeMoreFrecentPages(firstIndex: Bool) async throws {
        let database = try await Self.fixture(firstIndex: firstIndex)
        // swift.org and swiftpackageindex.com start with "sw"; github.com/apple/swift is more
        // frecent but only has a word that does.
        let expected = [
            "https://www.swift.org/", "https://swiftpackageindex.com/",
            "https://github.com/apple/swift", "https://developer.apple.com/documentation/swiftui",
        ]
        #expect(try await Self.history(database, "sw") == expected)
        #expect(try await Self.history(database, "swi") == expected)
        #expect(try await Self.history(database, "swift") == expected)
        #expect(try await Self.history(database, "sw", limit: 8) == expected + [
            "https://forums.swift.org/", "https://en.wikipedia.org/wiki/Swift_(programming_language)",
        ])
        #expect(try await Self.topHit(database, "sw") == "https://www.swift.org/")
    }

    @Test(arguments: [false, true]) func exactHostComesFirst(firstIndex: Bool) async throws {
        let database = try await Self.fixture(firstIndex: firstIndex)
        #expect(try await Self.history(database, "swift.org") == ["https://www.swift.org/", "https://forums.swift.org/"])
        #expect(try await Self.topHit(database, "swift.org") == "https://www.swift.org/")
        #expect(try await Self.history(database, "git") == [
            "https://github.com/apple/swift", "https://github.com/", "https://gist.github.com/me/notes",
        ])
        #expect(try await Self.topHit(database, "git") == "https://github.com/")
        #expect(try await Self.history(database, "github.com/a") == ["https://github.com/apple/swift"])
        #expect(try await Self.topHit(database, "news") == "https://news.ycombinator.com/")
    }

    @Test(arguments: [false, true]) func typedVisitsOutrankMoreLinks(firstIndex: Bool) async throws {
        let database = try await Self.fixture(firstIndex: firstIndex)
        // The http variant of the linked page merges into it.
        #expect(try await Self.history(database, "recipe") == ["https://typed.example/recipes", "https://linked.example/recipes"])
        #expect(try await Self.history(database, "recipe box", limit: 8) == ["https://typed.example/recipes", "https://linked.example/recipes"])
    }

    @Test(arguments: [false, true]) func titlesMatchWordByWord(firstIndex: Bool) async throws {
        let database = try await Self.fixture(firstIndex: firstIndex)
        #expect(try await Self.history(database, "hacker") == ["https://news.ycombinator.com/"])
        #expect(try await Self.history(database, "programming") == [
            "https://github.com/apple/swift", "https://en.wikipedia.org/wiki/Swift_(programming_language)",
        ])
        #expect(try await Self.history(database, "apple swift") == [
            "https://github.com/apple/swift", "https://developer.apple.com/documentation/swiftui",
        ])
        #expect(try await Self.history(database, "swift doc") == ["https://developer.apple.com/documentation/swiftui"])
        #expect(try await Self.history(database, "cafe") == ["https://example.org/caf%C3%A9"])
        #expect(try await Self.history(database, "CRÈME") == ["https://example.org/caf%C3%A9"])
        #expect(try await Self.history(database, "zzz").isEmpty)
        #expect(try await Self.history(database, "...").isEmpty)
    }

    @Test(arguments: [false, true]) func deletedAndClearedHistoryIsGone(firstIndex: Bool) async throws {
        let database = try await Self.fixture(firstIndex: firstIndex)
        #expect(try await Self.history(database, "deleted").isEmpty)
        #expect(try await Self.history(database, "blog").isEmpty)
        #expect(try await Self.history(database, "github", limit: 8) == [
            "https://github.com/apple/swift", "https://github.com/", "https://gist.github.com/me/notes",
        ])
    }

    @Test(arguments: [false, true]) func historyScreenSearchFindsTheSamePages(firstIndex: Bool) async throws {
        let database = try await Self.fixture(firstIndex: firstIndex)
        let urls = Set(try await database.visits(matching: "swift", limit: 100).map(\.url.absoluteString))
        #expect(urls == [
            "https://github.com/apple/swift", "https://developer.apple.com/documentation/swiftui",
            "https://www.swift.org/", "https://swiftpackageindex.com/",
            "https://en.wikipedia.org/wiki/Swift_(programming_language)", "https://forums.swift.org/",
        ])
    }
}
