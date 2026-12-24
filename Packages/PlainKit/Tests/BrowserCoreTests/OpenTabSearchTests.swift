@testable import BrowserCore
import Foundation
import PlainTestSupport
import Testing

/// "Switch to Tab" and Search Tabs: which open tabs match what is typed, in which order, and how
/// they join the address bar's rows (docs/decisions.md, "Find an open tab").
@Suite struct OpenTabSearchTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func tab(_ url: String, _ title: String? = nil, ago: TimeInterval = 0, otherWindow: Bool = false) -> OpenTabSearch.Candidate {
        OpenTabSearch.Candidate(
            id: UUID(), url: URL(string: url)!, title: title, lastActiveAt: now.addingTimeInterval(-ago), isInOtherWindow: otherWindow
        )
    }

    func found(_ text: String, _ tabs: [OpenTabSearch.Candidate], limit: Int = 10) -> [String] {
        OpenTabSearch.matches(text, in: tabs, limit: limit).map(\.candidate.url.absoluteString)
    }

    @Test func oneLetterMatchesOnlyAnAddressesFirstWord() {
        let tabs = [tab("https://github.com/", "Code"), tab("https://example.com/g", "Gardening")]
        #expect(found("g", tabs) == ["https://github.com/"])
        // Scheme and www are dropped, as history drops them.
        #expect(found("https://www.g", tabs) == ["https://github.com/"])
    }

    @Test func wordsMatchTitlesAndAddressesAsPrefixes() {
        let tabs = [
            tab("https://news.example.com/a", "Café opening hours"),
            tab("https://shop.example.com/b", "Buy shoes"),
        ]
        #expect(found("cafe", tabs) == ["https://news.example.com/a"])
        #expect(found("CAFÉ open", tabs) == ["https://news.example.com/a"])
        // Every word must match, in the title or the address.
        #expect(found("shop shoes", tabs) == ["https://shop.example.com/b"])
        #expect(found("shop cafe", tabs).isEmpty)
        // A word is a prefix of a word, never the middle of one.
        #expect(found("hoes", tabs).isEmpty)
    }

    @Test func aTypedWordWithPunctuationIsARunOfWords() {
        let tabs = [tab("https://github.com/apple/swift", "apple/swift"), tab("https://gitlab.com/apple", "x")]
        #expect(found("github.com/ap", tabs) == ["https://github.com/apple/swift"])
        #expect(found("com/apple/sw", tabs) == ["https://github.com/apple/swift"])
        // Out of order is not a run.
        #expect(found("swift/apple", tabs).isEmpty)
    }

    @Test func exactAddressThenAddressPrefixThenWordsThenRecency() {
        let words = tab("https://blog.example.org/github-tips", "GitHub tips", ago: 0)
        let prefixOld = tab("https://github.com/apple", "Apple on GitHub", ago: 500)
        let prefixNew = tab("https://github.com/swift", "Swift on GitHub", ago: 10)
        let exact = tab("https://github.com/", "GitHub", ago: 900)
        let tabs = [words, prefixOld, prefixNew, exact]
        #expect(found("github.com", tabs) == [exact, prefixNew, prefixOld].map(\.url.absoluteString))
        #expect(found("github", tabs) == [prefixNew, prefixOld, exact, words].map(\.url.absoluteString))
        #expect(found("github", tabs, limit: 2) == [prefixNew, prefixOld].map(\.url.absoluteString))
    }

    @Test func nothingToSearchForMatchesNothing() {
        let tabs = [tab("https://example.com/", "Example")]
        #expect(found("", tabs).isEmpty)
        #expect(found("   ", tabs).isEmpty)
        #expect(found("-- //", tabs).isEmpty)
    }

    @Test func theIndexFollowsATabsNewTitle() {
        var index = OpenTabSearch.Index()
        var tab = tab("https://example.com/", "Old name")
        #expect(index.matches(.init("old"), in: [tab], limit: 2).count == 1)
        tab.title = "New name"
        #expect(index.matches(.init("old"), in: [tab], limit: 2).isEmpty)
        #expect(index.matches(.init("new"), in: [tab], limit: 2).count == 1)
    }

    /// A warm-up adopts only words that are current for the tabs as they are now.
    @Test func adoptKeepsOnlyCurrentWords() async {
        var tab = tab("https://example.com/", "Old name")
        let warmed = await OpenTabSearch.Index.warmed([tab])
        var index = OpenTabSearch.Index()
        index.adopt(warmed, current: [tab])
        #expect(index.matches(.init("old"), in: [tab], limit: 2).count == 1)
        // The tab was renamed after the warm-up read it: its words are not taken.
        tab.title = "New name"
        var fresh = OpenTabSearch.Index()
        fresh.adopt(warmed, current: [tab])
        #expect(fresh.matches(.init("new"), in: [tab], limit: 2).count == 1)
        #expect(fresh.matches(.init("old"), in: [tab], limit: 2).isEmpty)
    }

    /// A title that changes only in how it is encoded is folded again: SQLite cuts "ή" and
    /// "η" + a combining accent differently, though Swift calls the two strings equal.
    @Test func aRecodedTitleIsFoldedAgain() {
        var index = OpenTabSearch.Index()
        var tab = tab("https://el.example/", "Αθήνα")
        #expect(index.matches(.init("αθηνα"), in: [tab], limit: 2).isEmpty)
        tab.title = "Αθη\u{301}να"
        #expect(index.matches(.init("αθηνα"), in: [tab], limit: 2).count == 1)
    }

    @Test func wordsTokenizesAsciiAndUnicodeParity() {
        #expect(OpenTabSearch.words(of: "Hello_World-2026! Café/naïve") == ["hello", "world", "2026", "cafe", "naive"])
        // ASCII letter followed by a non-ASCII combining mark drops the combining mark as FTS5 does.
        #expect(OpenTabSearch.words(of: "Cafe\u{0301} RE\u{0301}SUME\u{0301}") == ["cafe", "resume"])
        // Precomposed non-Latin letters keep their diacritics; decomposed combining marks are dropped.
        #expect(OpenTabSearch.words(of: "Αθήνα й") == ["αθήνα", "й"])
        #expect(OpenTabSearch.words(of: "Αθη\u{0301}να") == ["αθηνα"])
        #expect(OpenTabSearch.words(of: "") == [])
        #expect(OpenTabSearch.words(of: "   ---___///   ") == [])
    }

    /// The shell's keystrokes never fold: a renamed tab matches by its old words and shows as
    /// stale, a new one is left out and stale, until a warm-up folds them off the main thread.
    @Test func aKeystrokeComparesOnlyFoldedWords() async {
        var renamed = tab("https://example.com/", "Old name")
        var index = OpenTabSearch.Index()
        index.adopt(await OpenTabSearch.Index.warmed([renamed]), current: [renamed])
        renamed.title = "New name"
        let added = tab("https://example.org/", "New page")
        let tabs = [renamed, added]
        #expect(index.stale(in: tabs).map(\.id) == [renamed.id, added.id])
        #expect(index.matches(.init("new"), in: tabs, limit: 5, foldsMissing: false).isEmpty)
        #expect(index.matches(.init("old"), in: tabs, limit: 5, foldsMissing: false).count == 1)
        index.adopt(await OpenTabSearch.Index.warmed(index.stale(in: tabs)), current: tabs)
        #expect(index.stale(in: tabs).isEmpty)
        #expect(index.matches(.init("new"), in: tabs, limit: 5, foldsMissing: false).count == 2)
    }

    @Test func tabsLeadTheRowsAndTakePageRowsPlaces() {
        let tabs = OpenTabSearch.matches("git", in: [tab("https://github.com/", "GitHub"), tab("https://gitlab.com/", "GitLab")], limit: 2)
        let suggestions: [AddressBarSuggestion] = [
            .page(url: URL(string: "https://github.com")!, title: "GitHub", isFavorite: false),
            .page(url: URL(string: "https://git-scm.com/")!, title: "Git", isFavorite: false),
            .page(url: URL(string: "https://gitea.io/")!, title: "Gitea", isFavorite: false),
            .page(url: URL(string: "https://gitbook.com/")!, title: "GitBook", isFavorite: false),
            .search("git tutorial"), .search("git commands"), .search("git reset"), .search("git log"), .search("git rm"),
        ]
        let merged = OpenTabSuggestions.merge(tabs: tabs, suggestions: suggestions)
        #expect(merged.tabs.count == 2)
        // github.com's page row goes (its tab stands for it); two page rows are left of four.
        let pages = merged.rest.compactMap { if case .page(let url, _, _, _) = $0 { url.host() } else { nil } }
        #expect(pages == ["git-scm.com", "gitea.io"])
        #expect(merged.tabs.count + merged.rest.count == FixedChoices.maxAddressBarSuggestions)
    }

    @Test func withoutTabsTheRowsAreUnchanged() {
        let suggestions: [AddressBarSuggestion] = [.search("a"), .search("b")]
        #expect(OpenTabSuggestions.merge(tabs: [], suggestions: suggestions).rest == suggestions)
    }

    /// A keystroke over many tabs stays far under a frame: the index folds each tab once.
    @Test func aKeystrokeOverFiveHundredTabsIsCheap() {
        let tabs = (0..<500).map { tab("https://site\($0).example.com/path/\($0)", "Page number \($0) about things", ago: Double($0)) }
        var index = OpenTabSearch.Index()
        // Thread CPU time, not wall time: the search is synchronous, and a loaded test Mac
        // preempting the thread must not fail it. The first keystroke folds every tab's words.
        let cold = ThreadCPU.measure { _ = index.matches(.init("pa"), in: tabs, limit: 2) }
        var warm: [Duration] = []
        for text in ["pag", "page", "page n", "page nu", "site4"] {
            warm.append(ThreadCPU.measure { _ = index.matches(.init(text), in: tabs, limit: 2) })
        }
        print("OpenTabSearch 500 tabs: first keystroke \(cold), then \(warm) (thread CPU)")
        // Generous for a Debug build; the phone's numbers come from the A/B.
        #expect(cold < .milliseconds(40), "\(cold)")
        #expect(warm.max()! < .milliseconds(8), "\(warm)")
    }
}
