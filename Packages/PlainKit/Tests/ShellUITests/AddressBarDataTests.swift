import BrowserCore
import Foundation
import PlainSQLite
@testable import ShellUI
@testable import Storage
import Testing

@MainActor
struct AddressBarDataTests {
    @Test func worksEmptyBeforeTheDatabaseOpens() async {
        let data = LiveAddressBarData()
        #expect(data.searchEngine == FixedChoices.defaultSearchEngine)
        #expect(await data.favorites().isEmpty)
        data.pageVisited(url: URL(string: "https://example.com")!, title: "Example")
    }

    @Test func favoritesComeFromTheDatabaseInOrder() async throws {
        let database = try AppDatabase.inMemory()
        try await database.addFavorite(url: URL(string: "https://a.example")!, title: "A")
        try await database.addFavorite(url: URL(string: "https://b.example")!, title: nil)
        let data = LiveAddressBarData()
        await data.attach(database)
        let favorites = await data.favorites()
        #expect(favorites.map(\.url.absoluteString) == ["https://a.example", "https://b.example"])
        #expect(favorites.first?.title == "A")
    }

    @Test func focusContentHasFavoritesAndRecentPagesButNoFavoriteTwice() async throws {
        let database = try AppDatabase.inMemory()
        try await database.addFavorite(url: URL(string: "https://fav.example")!, title: "Fav")
        let recorder = database.historyRecorder
        let now = Date()
        for (index, address) in ["https://old.example", "https://fav.example", "https://new.example"].enumerated() {
            await recorder.record(HistoryVisit(
                url: URL(string: address)!, title: nil, visitedAt: now.addingTimeInterval(Double(index)), kind: .link
            ))
        }
        await recorder.flush()
        let data = LiveAddressBarData()
        #expect(await data.focusContent() == .empty, "empty before the database opens")
        await data.attach(database)
        let content = await data.focusContent()
        #expect(content.favorites.map(\.title) == ["Fav"])
        #expect(content.recent.map(\.url.host) == ["new.example", "old.example"], "newest first; the favorite has its strip")
    }

    @Test func visitedPagesComeFirstThenEngineSuggestions() async throws {
        let database = try AppDatabase.inMemory()
        let data = LiveAddressBarData { SuggestionClient(http: FakeEngine(body: #"["swift docs", ["swift.org", "swift ownership"]]"#)) }
        await data.attach(database)
        data.pageVisited(url: URL(string: "https://swift.org/documentation")!, title: "Swift Docs")
        await data.flush()

        var updates: [[AddressBarSuggestion]] = []
        // Words, not an address: "swift.o" would be held back from the engine (`SuggestionPolicy`).
        await data.suggestions(for: "swift docs") { updates.append($0) }

        #expect(updates.count == 2)
        #expect(updates.first == [.page(url: URL(string: "https://swift.org/documentation")!, title: "Swift Docs", isFavorite: false)])
        #expect(updates.last?.dropFirst() == [.search("swift.org"), .search("swift ownership")])
    }

    // MARK: Calm updates while typing (docs/feedback.md, suggestions flicker)

    private static let answers: [String: [String]] = [
        "swift": ["swift docs", "swift ownership"],
        "kotl": ["kotlin docs", "kotl app"],
        "kotli": ["kotlin docs", "kotlin coroutines"],
        "swiftx": ["swiftx one", "swiftx two"],
        "kotlin": ["kotlin docs", "kotlin coroutines"],
    ]

    private static func searches(_ list: [AddressBarSuggestion]) -> [String] {
        list.compactMap { if case .search(let query) = $0 { query } else { nil } }
    }

    @Test func theFirstListForAKeystrokeAlreadyHasTheCachedEngineRows() async throws {
        // A hold of a minute, so a loaded Mac's slow delivery of the fake's answer is not read as a
        // late one.
        let data = LiveAddressBarData(
            makeClient: { SuggestionClient(http: ByQueryEngine(answers: Self.answers)) }, holdWindow: .seconds(60)
        )
        await data.attach(try AppDatabase.inMemory())
        await data.suggestions(for: "kotl") { _ in }

        var updates: [[AddressBarSuggestion]] = []
        await data.suggestions(for: "kotli") { updates.append($0) }
        // The row the cache has no match for holds its place until the answer comes.
        #expect(updates.map(Self.searches) == [["kotlin docs", "kotl app"], ["kotlin docs", "kotlin coroutines"]])
    }

    @Test func engineRowsStayInPlaceUntilTheNextAnswer() async throws {
        // A hold of a minute, so a loaded Mac's slow delivery of the fake's answer is not read as a
        // late one.
        let data = LiveAddressBarData(
            makeClient: { SuggestionClient(http: ByQueryEngine(answers: Self.answers)) }, holdWindow: .seconds(60)
        )
        await data.attach(try AppDatabase.inMemory())
        await data.suggestions(for: "swift") { _ in }

        var updates: [[AddressBarSuggestion]] = []
        // The "swift" rows hold until the answer replaces them.
        await data.suggestions(for: "swiftx") { updates.append($0) }
        #expect(updates.map(Self.searches) == [["swift docs", "swift ownership"], ["swiftx one", "swiftx two"]])
    }

    @Test func heldEngineRowsGoWhenTheAnswerIsLate() async throws {
        let data = LiveAddressBarData {
            SuggestionClient(http: ByQueryEngine(answers: Self.answers, delays: ["swiftx": .milliseconds(400)]))
        }
        await data.attach(try AppDatabase.inMemory())
        await data.suggestions(for: "swift") { _ in }

        var updates: [[AddressBarSuggestion]] = []
        await data.suggestions(for: "swiftx") { updates.append($0) }
        #expect(updates.map(Self.searches) == [["swift docs", "swift ownership"], [], ["swiftx one", "swiftx two"]])
    }

    @Test func rowsForOtherTextAreNeverHeld() async throws {
        let data = LiveAddressBarData { SuggestionClient(http: ByQueryEngine(answers: Self.answers)) }
        await data.attach(try AppDatabase.inMemory())
        await data.suggestions(for: "swift") { _ in }

        var updates: [[AddressBarSuggestion]] = []
        // The field was cleared and new text typed: nothing held.
        await data.suggestions(for: "kotlin") { updates.append($0) }
        #expect(updates.map(Self.searches) == [[], ["kotlin docs", "kotlin coroutines"]])
    }

    @Test func rowsNeverComeBackAfterTheFieldWasCleared() async throws {
        let data = LiveAddressBarData { SuggestionClient(http: ByQueryEngine(answers: Self.answers)) }
        await data.attach(try AppDatabase.inMemory())
        await data.suggestions(for: "swift") { _ in }

        var updates: [[AddressBarSuggestion]] = []
        // More than one keystroke on from "swift".
        await data.suggestions(for: "s") { updates.append($0) }
        #expect(updates.first.map(Self.searches) == [])
    }

    @Test func addressesNeverHoldEngineRows() async throws {
        let data = LiveAddressBarData { SuggestionClient(http: ByQueryEngine(answers: Self.answers)) }
        await data.attach(try AppDatabase.inMemory())
        await data.suggestions(for: "swift") { _ in }

        var updates: [[AddressBarSuggestion]] = []
        // An address is never sent to the engine, so no answer is coming.
        await data.suggestions(for: "swift.org") { updates.append($0) }
        #expect(updates.map(Self.searches) == [[]])
    }

    @Test func savedSettingsTakeEffectForTheNextSearch() async throws {
        let database = try AppDatabase.inMemory()
        let data = LiveAddressBarData()
        await data.attach(database)
        let store = LiveSettingsStore(database: database) { data.apply($0) }
        var settings = try await store.settings()
        settings.searchEngine = .duckDuckGo
        settings.archiveAfter = .oneWeek
        try await store.saveSettings(settings)
        #expect(data.searchEngine == .duckDuckGo)
        #expect(data.settings.archiveAfter == .oneWeek)
        // Stored too, for the next launch.
        #expect(try await database.settings().searchEngine == .duckDuckGo)
        #expect(AddressBarInput("plain browser")?.destination(searchingWith: data.searchEngine)?.host() == "duckduckgo.com")
    }

    @Test func favoritesAreAddedAndRemovedByAddress() async throws {
        let database = try AppDatabase.inMemory()
        let data = LiveAddressBarData()
        let url = URL(string: "https://a.example/page")!
        #expect(await data.setFavorite(true, url: url, title: "A") == false, "nothing to write to before attach")
        await data.attach(database)
        #expect(await data.isFavorite(url) == false)
        #expect(await data.setFavorite(true, url: url, title: "  "))
        #expect(await data.isFavorite(url))
        #expect(await data.favorites().first?.title == nil, "a blank title falls back to the address")
        #expect(await data.setFavorite(false, url: url, title: nil))
        #expect(await data.isFavorite(url) == false)
    }

    /// "No favorite, not saved" would offer to add what is there already.
    @Test func marksThatCannotBeReadAreNotKnown() async throws {
        let database = try AppDatabase.inMemory()
        let data = LiveAddressBarData()
        let url = URL(string: "https://a.example/page")!
        let early: PageMarks? = await data.pageMarks(for: url)
        #expect(early == nil, "the database is not open yet")
        await data.attach(database)
        #expect(await data.setFavorite(true, url: url, title: "A"))
        let read: PageMarks? = await data.pageMarks(for: url)
        #expect(read?.isFavorite == true)
        #expect(read?.isSaved == false)
        try await database.writer.write { db in try db.execute(sql: "DROP TABLE \"\(Schema.readingListItem)\"") }
        let failed: PageMarks? = await data.pageMarks(for: url)
        #expect(failed == nil)
    }

    @Test func historyGoesThroughTheDatabaseRecorder() async throws {
        let database = try AppDatabase.inMemory()
        let data = LiveAddressBarData()
        await data.attach(database)
        let url = URL(string: "https://example.com/x")!
        data.pageVisited(url: url, title: nil)
        data.pageTitleChanged(url: url, title: "Example X", profile: Profile.defaultID)
        await data.flush()
        #expect(try await database.visits(matching: "example x", limit: 10).map(\.title) == ["Example X"])
    }

    @Test func eachProfileHasItsOwnHistoryAndFavorites() async throws {
        let personal = try AppDatabase.inMemory()
        let work = try AppDatabase.inMemory()
        let workID = UUID()
        let data = LiveAddressBarData()
        await data.attach(personal) { $0 == workID ? work : nil }
        let home = URL(string: "https://home.example/")!, office = URL(string: "https://office.example/")!
        data.pageVisited(url: home, title: "Home", kind: .link, profile: Profile.defaultID)
        data.pageVisited(url: office, title: "Office", kind: .link, profile: workID)
        data.profile = workID
        #expect(await data.setFavorite(true, url: office, title: "Office"))
        await data.flush()
        #expect(try await personal.visits(matching: "", limit: 10).map(\.title) == ["Home"])
        #expect(try await work.visits(matching: "", limit: 10).map(\.title) == ["Office"])
        #expect(await data.favorites().map(\.url) == [office])
        var rows: [AddressBarSuggestion] = []
        await data.suggestions(for: "home") { rows = $0 }
        #expect(!rows.contains { if case .page = $0 { true } else { false } }, "Personal's pages never suggest in Work")
        data.profile = Profile.defaultID
        #expect(await data.favorites().isEmpty)
        #expect(try await personal.favorites().isEmpty)
    }

    @Test func historyScreenSeesAndDeletesVisitsStillQueuedInTheShell() async throws {
        let database = try AppDatabase.inMemory()
        let data = LiveAddressBarData()
        await data.attach(database)
        let sheets = FeatureSheets(addressBar: data)
        sheets.attach(database)
        let store = try #require(sheets.makeHistoryStore())

        let url = URL(string: "https://just.example/now")!
        data.pageVisited(url: url, title: "Just Now")
        // No flush and no wait: the screen still shows the page.
        #expect(try await store.visits(matching: "", limit: 10).map(\.url) == [url])

        data.pageVisited(url: url, title: "Again")
        try await store.deleteHistory(for: url)
        await data.flush()
        #expect(try await database.recentVisits(limit: 10).isEmpty, "a queued visit must not come back after a delete")

        data.pageVisited(url: url, title: "Third")
        try await store.clearHistory(since: nil)
        await data.flush()
        #expect(try await database.recentVisits(limit: 10).isEmpty)
    }

    @Test func settingsModelIsSharedAcrossPresentations() async throws {
        let database = try AppDatabase.inMemory()
        let sheets = FeatureSheets(addressBar: LiveAddressBarData())
        #expect(sheets.makeSettingsModel() == nil, "nothing before the database opens")
        sheets.attach(database)
        let first = try #require(sheets.makeSettingsModel())
        #expect(sheets.makeSettingsModel() === first)
    }

    @Test func typedVisitsAndPickedSuggestionsRankFirst() async throws {
        let database = try AppDatabase.inMemory()
        let data = LiveAddressBarData { SuggestionClient(http: FakeEngine(body: #"["x", []]"#)) }
        await data.attach(database)
        let linked = URL(string: "https://example.com/linked")!
        let typed = URL(string: "https://example.com/typed")!
        // Same visit count; the typed one weighs more.
        data.pageVisited(url: linked, title: "Example Page")
        data.pageVisited(url: typed, title: "Example Page", kind: .typed, profile: Profile.defaultID)
        await data.flush()
        var pages: [URL] = []
        await data.suggestions(for: "example page") { updates in
            pages = updates.compactMap { if case .page(let url, _, _, _) = $0 { url } else { nil } }
        }
        #expect(pages.first == typed)

        data.suggestionPicked(input: "example page", url: linked)
        await data.flush()
        await data.suggestions(for: "example page") { updates in
            pages = updates.compactMap { if case .page(let url, _, _, _) = $0 { url } else { nil } }
        }
        #expect(pages.first == linked)
    }

    @Test func launchFocusPreconnectsOnlyAfterTheFirstFrame() {
        var made = 0
        let data = LiveAddressBarData {
            made += 1
            return SuggestionClient(http: FakeEngine(body: #"["x", []]"#))
        }
        data.prepareForTyping()
        #expect(made == 0, "no URL session on the launch path")
        data.firstFrameDidCommit()
        #expect(made == 1, "the held-back preconnect runs after the first frame")
        data.prepareForTyping()
        #expect(made == 1)
    }

    @Test func onlyWebPagesAreRecorded() {
        #expect(LiveAddressBarData.isRecordable(URL(string: "https://example.com")!))
        #expect(LiveAddressBarData.isRecordable(URL(string: "http://localhost:8080/a")!))
        #expect(!LiveAddressBarData.isRecordable(URL(string: "about:blank")!))
    }
}

private struct FakeEngine: HTTPLoading {
    let body: String

    func load(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
    }
}

/// Answers each query from `answers` (an empty list otherwise), after `delays[query]` when given.
private struct ByQueryEngine: HTTPLoading {
    let answers: [String: [String]]
    var delays: [String: Duration] = [:]

    func load(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let components = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        let query = components?.queryItems?.first { $0.name == "q" }?.value ?? ""
        if let delay = delays[query] { try await Task.sleep(for: delay) }
        let body = try JSONSerialization.data(withJSONObject: [query, answers[query] ?? []] as [Any])
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (body, response)
    }
}
