import BrowserCore
import Foundation
import Testing

@Suite struct InlineCompletionTests {
    func page(_ url: String, frecency: Double? = nil, favorite: Bool = false, adaptive: Double? = nil) -> PageCandidate {
        PageCandidate(url: URL(string: url)!, title: nil, frecency: frecency, isFavorite: favorite, adaptiveUse: adaptive)
    }

    /// The completion as the shell makes it: from the rows `merge` gives for `typed`.
    func complete(_ typed: String, _ history: [PageCandidate], favorites: [PageCandidate] = [], tabs: [String] = [])
        -> InlineCompletion?
    {
        let rows = AddressBarSuggestions.merge(query: typed, history: history, favorites: favorites, searches: ["\(typed) search"])
        let pages = rows.compactMap { if case .page(let url, _, _, _) = $0 { url } else { nil } }
        return InlineCompletion.make(typed: typed, pages: pages, tabs: tabs.map { URL(string: $0)! })
    }

    func suffix(_ typed: String, _ history: [PageCandidate], favorites: [PageCandidate] = [], tabs: [String] = []) -> String? {
        complete(typed, history, favorites: favorites, tabs: tabs)?.suffix
    }

    let github = [
        PageCandidate(url: URL(string: "https://github.com/apple/swift")!, title: nil, frecency: 90, isFavorite: false),
        PageCandidate(url: URL(string: "https://github.com/")!, title: nil, frecency: 5, isFavorite: false),
    ]

    // MARK: Hosts first

    @Test func completesTheSiteFromTheFirstLetter() {
        #expect(suffix("g", github) == "ithub.com")
        #expect(suffix("git", github) == "hub.com")
        #expect(suffix("github.co", github) == "m")
    }

    @Test func completesTheRootEvenWhenOnlyDeeperPagesWereVisited() {
        let deep = [page("https://www.github.com/apple/swift?tab=readme#top", frecency: 9)]
        let completion = complete("git", deep)
        #expect(completion?.suffix == "hub.com")
        #expect(completion?.url.absoluteString == "https://www.github.com/")
    }

    @Test func schemesAndWwwAreSetAsideLikeSafari() {
        let example = [page("https://www.example.com/", frecency: 3)]
        #expect(suffix("exa", example) == "mple.com")
        #expect(suffix("www.exa", example) == "mple.com")
        #expect(suffix("https://exa", example) == "mple.com")
        #expect(suffix("https://www.exa", example) == "mple.com")
        #expect(complete("https://www.exa", example)?.text == "https://www.example.com")
        #expect(complete("exa", example)?.url.absoluteString == "https://www.example.com/")
    }

    @Test func aTypedSchemeOrWwwMustBeThePages() {
        // What Return opens is what the field reads: never http for a typed https, never a host
        // without www. for a typed www.
        let plain = [page("http://example.com/", frecency: 3)]
        #expect(suffix("https://exa", plain) == nil)
        #expect(suffix("http://exa", plain) == "mple.com")
        #expect(suffix("HTTP://exa", plain) == "mple.com")
        #expect(suffix("www.exa", plain) == nil)
        #expect(suffix("exa", plain) == "mple.com")
    }

    @Test func aPathMatchesLetterForLetter() {
        let docs = [page("https://site.example/DocsPage", frecency: 3)]
        #expect(suffix("site.example/Docs", docs) == "Page")
        #expect(suffix("SITE.example/Docs", docs) == "Page")
        #expect(suffix("site.example/docs", docs) == nil)
        let completion = InlineCompletion(typed: "site.example/D", suffix: "ocsPage", url: URL(string: "https://site.example/DocsPage")!)
        #expect(completion.narrowed(to: "site.example/Do")?.suffix == "csPage")
        #expect(completion.narrowed(to: "site.example/DO") == nil)
        let host = InlineCompletion(typed: "https://www.Ex", suffix: "ample.com", url: URL(string: "https://www.example.com/")!)
        #expect(host.narrowed(to: "https://www.ExA")?.suffix == "mple.com")
    }

    @Test func keepsTheTypedCase() {
        let completion = complete("GitH", github)
        #expect(completion?.text == "GitHub.com")
        #expect(completion?.typed == "GitH")
    }

    @Test func aPortIsPartOfTheHost() {
        #expect(suffix("localhost:30", [page("http://localhost:3000/app", frecency: 2)]) == "00")
    }

    @Test func subdomainsCompleteOnlyFromTheirOwnStart() {
        let mail = [page("https://mail.google.com/mail/u/0/", frecency: 8)]
        #expect(suffix("mail.g", mail) == "oogle.com")
        #expect(suffix("goo", mail) == nil)
    }

    @Test func rankedByFrecencyWithFavoritesFirst() {
        let history = [page("https://gitlab.com/", frecency: 2), page("https://github.com/", frecency: 40)]
        #expect(suffix("git", history) == "hub.com")
        #expect(suffix("git", history, favorites: [page("https://gitlab.com/", favorite: true)]) == "lab.com")
    }

    @Test func aPageThatMatchesOnlyByTitleOrPathCompletesNothing() {
        #expect(suffix("git", [page("https://news.example/git-tips", frecency: 50)]) == nil)
    }

    @Test func aDeepPagePickedForThisTextCompletesNothingWhileTheTextIsAHost() {
        // The top row is the adaptive pick (a deep page): the field would disagree with it.
        let history = [page("https://github.com/", frecency: 50), page("https://github.com/apple/swift", frecency: 1, adaptive: 2)]
        #expect(suffix("git", history) == nil)
    }

    // MARK: Paths

    @Test func aPathCompletesOnlyOnceTheTextReachesIt() {
        let history = [
            page("https://github.com/", frecency: 50),
            page("https://github.com/apple/swift", frecency: 10),
            page("https://github.com/apple/swift-testing", frecency: 20),
        ]
        #expect(suffix("github.com/ap", history) == "ple/swift-testing")
        #expect(suffix("github.com/", history) == "apple/swift-testing")
    }

    @Test func aTextThatIsAlreadyAPageCompletesNothing() {
        let history = [page("https://github.com/apple/swift", frecency: 10), page("https://github.com/apple/swift-testing", frecency: 20)]
        #expect(suffix("github.com/apple/swift", history) == nil)
        #expect(suffix("github.com", [page("https://github.com/", frecency: 1)]) == nil)
        #expect(suffix("https://www.github.com", [page("https://github.com/", frecency: 1)]) == nil)
    }

    @Test func neverIntoAQueryString() {
        let history = [page("https://shop.example/items?id=42", frecency: 9)]
        #expect(suffix("shop.example/it", history) == nil)
        #expect(suffix("shop.example/items?", history) == nil)
        #expect(suffix("sho", history) == "p.example")
    }

    @Test func neverFromASearch() {
        // A search engine's results page, even one with its query in the path's place.
        let searches = [page("https://www.google.com/search?q=private+thing", frecency: 99)]
        #expect(suffix("google.com/s", searches) == nil)
        #expect(suffix("goo", searches) == "gle.com")
        // The engines' suggestions are never a source: only page rows are.
        #expect(suffix("how", []) == nil)
        // Text with a space is a search, never an address to complete.
        #expect(suffix("git hub", github) == nil)
        #expect(suffix("git ", github) == nil)
        #expect(suffix(" git", github) == nil)
    }

    @Test func resultsPagesOfEveryEngineAreLeftOut() throws {
        let custom = try SearchEngine.custom(name: "Find", template: "https://find.example/search/%s")
        for engine in SearchEngine.catalog + [custom] {
            let results = try #require(engine.resultsURL(for: "secret words"))
            let key = AddressBarSuggestions.addressKey(results)
            // The host and a slash: past the host, so the page itself would be the completion.
            let typed = AddressBarSuggestions.siteKey(key) + "/"
            #expect(InlineCompletion.make(typed: typed, pages: [results], engines: [engine]) == nil, "\(engine.name)")
        }
        // The custom engine's results are a path, with no query string: only the engine check
        // keeps them out.
        let page = URL(string: "https://find.example/search/secret")!
        #expect(InlineCompletion.make(typed: "find.example/", pages: [page], engines: []) != nil)
        #expect(InlineCompletion.make(typed: "find.example/", pages: [page], engines: [custom]) == nil)
        #expect(InlineCompletion.make(typed: "find.example/a", pages: [URL(string: "https://find.example/about")!], engines: [custom])?
            .suffix == "bout")
    }

    @Test func aTemplateInAnotherScriptIsReadAsItsPagesAre() throws {
        let custom = try SearchEngine.custom(name: "Find", template: "https://find.example/検索/%s")
        let results = try #require(custom.resultsURL(for: "secret"))
        #expect(InlineCompletion.make(typed: "find.example/", pages: [results], engines: []) != nil)
        #expect(InlineCompletion.make(typed: "find.example/", pages: [results], engines: [custom]) == nil)
    }

    @Test func aQueryInTheHostIsNeverCompleted() throws {
        let custom = try SearchEngine.custom(name: "Find", template: "https://%s.search.example/")
        let results = try #require(custom.resultsURL(for: "secret"))
        #expect(InlineCompletion.make(typed: "sec", pages: [results], engines: [custom]) == nil)
        #expect(InlineCompletion.make(typed: "search.ex", pages: [URL(string: "https://search.example/")!], engines: [custom])?
            .suffix == "ample")
    }

    @Test func neverOpensAFragmentTheFieldDoesNotShow() {
        let completion = InlineCompletion.make(typed: "site.example/gu", pages: [URL(string: "https://site.example/guide#install")!])
        #expect(completion?.suffix == "ide")
        #expect(completion?.url.absoluteString == "https://site.example/guide")
    }

    @Test func onlyWebPages() {
        #expect(InlineCompletion.make(typed: "fil", pages: [URL(string: "file:///Users/me/file.html")!]) == nil)
        #expect(InlineCompletion.make(typed: "abo", pages: [URL(string: "about:blank")!]) == nil)
    }

    // MARK: Open tabs

    @Test func anOpenTabCompletesWhenNoPageRowDoes() {
        let completion = complete("exa", [], tabs: ["https://example.com/"])
        #expect(completion?.suffix == "mple.com")
        #expect(completion?.url.absoluteString == "https://example.com/")
    }

    @Test func theTopPageRowWinsOverATab() {
        #expect(suffix("git", github, tabs: ["https://gitlab.com/"]) == "hub.com")
    }

    @Test func aTabOnADeepPageCompletesNothingWhileTheTextIsAHost() {
        #expect(suffix("exa", [], tabs: ["https://example.com/a/b"]) == nil)
        #expect(suffix("example.com/a", [], tabs: ["https://example.com/a/b"]) == "/b")
    }

    @Test func noTabsMeansNoTabCompletion() {
        // The shell passes no tabs in a private field.
        #expect(InlineCompletion.make(typed: "exa", pages: [], tabs: []) == nil)
    }

    // MARK: Text the field can't complete

    @Test func rightToLeftTextIsNeverCompleted() {
        #expect(InlineCompletion.hasRightToLeftText("שלום"))
        #expect(InlineCompletion.hasRightToLeftText("مرحبا"))
        #expect(InlineCompletion.hasRightToLeftText("git\u{200F}"))
        #expect(!InlineCompletion.hasRightToLeftText("github.com/日本"))
        let hebrew = [page("https://xn--4dbrk0ce.example/", frecency: 3)]
        #expect(suffix("ש", hebrew) == nil)
        #expect(InlineCompletion.make(typed: "git\u{200F}", pages: [URL(string: "https://github.com/")!]) == nil)
    }

    @Test func emptyOrOnlyASchemeCompletesNothing() {
        #expect(suffix("", github) == nil)
        #expect(suffix("https://", github) == nil)
        #expect(suffix("www.", github) == nil)
    }

    @Test func nonASCIITextNeverCutsAnAddressInTheWrongPlace() {
        // "K" (Kelvin) lowercases to "k": the cut must still fall where the typed text ends.
        let completion = InlineCompletion.make(typed: "\u{212A}ag", pages: [URL(string: "https://kagi.com/")!])
        #expect(completion?.suffix == "i.com")
        // An international host completes as its address reads, whichever form it is kept in.
        let international = URL(string: "https://xn--tdaa.example/")!
        if let completion = InlineCompletion.make(typed: "ü", pages: [international]) {
            #expect(completion.text == AddressBarSuggestions.addressKey(international))
        }
    }

    // MARK: Narrowing as the user types on

    @Test func typingAlongTheCompletionNarrowsIt() {
        let completion = InlineCompletion(typed: "git", suffix: "hub.com", url: URL(string: "https://github.com/")!)
        #expect(completion.narrowed(to: "gith")?.suffix == "ub.com")
        #expect(completion.narrowed(to: "gitH")?.suffix == "ub.com")
        #expect(completion.narrowed(to: "github.co")?.suffix == "m")
        #expect(completion.narrowed(to: "gith")?.url == completion.url)
    }

    @Test func typingOffTheCompletionOrToItsEndEndsIt() {
        let completion = InlineCompletion(typed: "git", suffix: "hub.com", url: URL(string: "https://github.com/")!)
        #expect(completion.narrowed(to: "gitl") == nil)
        #expect(completion.narrowed(to: "github.com") == nil)
        #expect(completion.narrowed(to: "git") == nil)
        #expect(completion.narrowed(to: "gi") == nil)
        #expect(completion.narrowed(to: "xgith") == nil)
        #expect(completion.narrowed(to: "git h") == nil)
    }

    @Test func theTopRowAndTheCompletionNameTheSamePage() {
        let history = [
            page("https://gitlab.com/", frecency: 30),
            page("https://github.com/explore", frecency: 90),
            page("https://example.org/git", frecency: 100),
        ]
        for typed in ["g", "gi", "git", "gith", "gitl", "github.com/e"] {
            let rows = AddressBarSuggestions.merge(query: typed, history: history, favorites: [], searches: [])
            let top = rows.first.flatMap { if case .page(let url, _, _, _) = $0 { url } else { nil } }
            guard let completion = complete(typed, history) else { continue }
            #expect(top.map(AddressBarSuggestions.addressKey) == completion.key, "\(typed)")
        }
    }
}
