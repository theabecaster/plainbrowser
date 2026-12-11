import BrowserCore
import Foundation
import PlainSQLite
@testable import Storage
import Testing

/// Open tabs match the typed text exactly as history does (docs/decisions.md, "Find an open
/// tab"): `OpenTabSearch`, in memory, against the history query's own FTS5 pattern
/// (`HistoryQuery`) on a table cut as history's index cuts it (`unicode61 remove_diacritics 2`,
/// the title and `searchableAddress`).
@Suite struct OpenTabParityTests {
    static let pages: [(String, String?)] = [
        ("https://github.com/apple/swift", "apple/swift: The Swift Programming Language"),
        ("https://www.github.com/", "GitHub"),
        ("https://gitlab.com/explore", "Explore projects · GitLab"),
        ("https://news.ycombinator.com/item?id=1", "Show HN: Café crème — a tiny café app"),
        ("http://localhost:8080/admin", nil),
        ("https://de.wikipedia.org/wiki/M%C3%BCnchen", "München – Wikipedia"),
        ("https://example.com/a-b_c.d/e?x=1&y=two#frag", "Résumé tips (2026)"),
        ("https://www.apple.com/iphone/", "iPhone - Apple"),
        ("https://developer.apple.com/documentation/uikit", "UIKit | Apple Developer Documentation"),
        ("https://example.org/über/straße", "Über die Straße"),
        ("https://192.168.1.10/status", "Router status"),
        ("https://xn--caf-dma.example/", "Ñandú ñu"),
        ("https://docs.swift.org/swift-book/", "The Swift Programming Language (6)"),
        ("https://mail.example.com/inbox", "Inbox (3) - mail"),
        ("https://el.example/athina", "Αθήνα — Ακρόπολη"),
        ("https://ru.example/moskva", "Москва и Йошкар-Ола"),
        ("https://vi.example/", "Tiếng Việt Đà Nẵng"),
        ("https://ja.example/", "東京タワー"),
        ("https://el.example/decomposed", "Αθη\u{301}να e\u{301}te\u{301}"),
    ]

    static let queries = [
        "g", "gi", "git", "github", "github.com", "github.com/ap", "https://www.github.com/apple/sw", "www.gi",
        "swift", "swift prog", "programming swift", "apple swift", "cafe", "CAFÉ CRÈME", "creme", "show hn",
        "muenchen", "münchen", "munchen", "wiki/m", "resume", "résumé tips", "2026", "a-b", "a-b_c", "c.d/e",
        "über", "uber str", "strasse", "localhost", "localhost:8080", "192.168", "192.168.1.10/st",
        "nandu", "ñu", "inbox (3", "doc", "documentation uikit", "dev apple", "x=1", "two", "frag", "l",
        "lo", "e", "ex", "xn", "a\u{0}b", "tips\ttips", "the swift", "the programming",
        "αθηνα", "αθήνα", "ΑΘΉΝΑ", "ακρο", "москва", "йош", "иош", "tieng", "tiếng viet", "da nang", "đà", "東京", "タワー", "ete", "e\u{301}te", "été",
    ]

    @Test func openTabsMatchWhatHistoryWouldMatch() throws {
        let db = try InMemoryDatabase()
        let candidates = Self.pages.map { url, title in
            OpenTabSearch.Candidate(id: UUID(), url: URL(string: url)!, title: title, lastActiveAt: .now)
        }
        try db.bootstrapWrite { db in
            try db.execute(sql: """
                CREATE VIRTUAL TABLE t USING fts5(title, address, tokenize='unicode61 remove_diacritics 2', prefix='1 2 3 4')
                """)
            for (index, candidate) in candidates.enumerated() {
                try db.execute(
                    sql: "INSERT INTO t(rowid, title, address) VALUES (?, ?, ?)",
                    arguments: [index + 1, candidate.title, HistoryPlace.searchableAddress(candidate.url)]
                )
                // The two keep one address.
                #expect(HistoryPlace.searchableAddress(candidate.url) == OpenTabSearch.searchableAddress(candidate.url))
            }
        }
        for query in Self.queries {
            let expected: Set<Int>
            if let pattern = HistoryQuery(query).pattern {
                expected = try db.bootstrapRead { db in
                    Set(try Int.fetchAll(db, sql: "SELECT rowid FROM t WHERE t MATCH ? ORDER BY rowid", arguments: [pattern]))
                }
            } else {
                expected = []
            }
            let found = Set(OpenTabSearch.matches(query, in: candidates, limit: 100).compactMap { match in
                candidates.firstIndex { $0.id == match.candidate.id }.map { $0 + 1 }
            })
            #expect(found == expected, "\(query.debugDescription)")
        }
    }
}
