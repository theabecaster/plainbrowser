import BrowserCore
@testable import FeatureUI
import Foundation
import Storage
import Testing

/// History in memory with the calls the model makes recorded.
actor FakeHistory {
    var visits: [HistoryVisit]
    private(set) var queries: [String] = []
    private(set) var clearedSince: [Date?] = []
    var failNext = false
    var failNextRead = false

    init(_ visits: [HistoryVisit]) {
        self.visits = visits.sorted { $0.visitedAt > $1.visitedAt }
    }

    func failNextCall() { failNext = true }
    func failNextReadCall() { failNextRead = true }
    func prepend(_ visit: HistoryVisit) { visits.insert(visit, at: 0) }
    func updateTitle(id: Int64, to title: String?) {
        if let index = visits.firstIndex(where: { $0.id == id }) {
            visits[index].title = title
        }
    }
    func replaceVisit(at index: Int, with visit: HistoryVisit) {
        visits[index] = visit
    }

    func visits(matching query: String, limit: Int) async throws -> [HistoryVisit] {
        queries.append(query)
        if failNext { failNext = false; throw CancellationError() }
        if failNextRead { failNextRead = false; throw URLError(.cannotOpenFile) }
        let matches = query.isEmpty ? visits : visits.filter { ($0.title ?? "").localizedCaseInsensitiveContains(query) }
        return Array(matches.prefix(limit))
    }

    func deleteHistory(for url: URL) async throws {
        if failNext { failNext = false; throw URLError(.unknown) }
        visits.removeAll { $0.url == url }
    }

    func clearHistory(since start: Date?) async throws {
        clearedSince.append(start)
        visits.removeAll { start == nil || $0.visitedAt >= start! }
    }
}

// In an extension: declared on the actor, Xcode's iOS build inferred `nonisolated` onto it from
// the nonisolated protocol and failed ("'nonisolated' on an actor's synchronous initializer").
extension FakeHistory: HistoryStoring {}

/// History whose next read waits until released, returning what was stored when it started.
actor GatedHistory: HistoryStoring {
    var visits: [HistoryVisit]
    private var armed = false
    private var waiting: CheckedContinuation<Void, Never>?

    init(_ visits: [HistoryVisit]) { self.visits = visits }

    func arm() { armed = true }
    var isWaiting: Bool { waiting != nil }
    func release() { waiting?.resume(); waiting = nil }

    func visits(matching query: String, limit: Int) async throws -> [HistoryVisit] {
        let snapshot = Array(visits.filter { query.isEmpty || ($0.title ?? "").contains(query) }.prefix(limit))
        if armed {
            armed = false
            await withCheckedContinuation { waiting = $0 }
        }
        return snapshot
    }

    private var deleteArmed = false
    private var deleteWaiting: CheckedContinuation<Void, Never>?
    func armDelete() { deleteArmed = true }
    var isDeleteWaiting: Bool { deleteWaiting != nil }
    func releaseDelete() { deleteWaiting?.resume(); deleteWaiting = nil }

    func deleteHistory(for url: URL) async throws {
        if deleteArmed {
            deleteArmed = false
            await withCheckedContinuation { deleteWaiting = $0 }
        }
        visits.removeAll { $0.url == url }
    }
    func clearHistory(since start: Date?) async throws { visits.removeAll() }
}

@MainActor
@Suite struct HistoryModelTests {
    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }

    /// Wednesday 2026-11-25, 15:00 New York.
    static let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 25, hour: 15))!

    static func visit(_ id: Int64, _ host: String, _ title: String?, hoursAgo: Double) -> HistoryVisit {
        var visit = HistoryVisit(url: URL(string: "https://www.\(host)/page/")!, title: title, visitedAt: now.addingTimeInterval(-hoursAgo * 3600))
        visit.id = id
        return visit
    }

    static let sample = [
        visit(1, "a.example", "Alpha", hoursAgo: 0.5),
        visit(2, "b.example", nil, hoursAgo: 2),
        visit(3, "c.example", "Gamma", hoursAgo: 20),
        visit(4, "d.example", "Delta", hoursAgo: 24 * 5),
        visit(5, "e.example", "Epsilon", hoursAgo: 24 * 400),
    ]

    func makeModel(_ store: any HistoryStoring) -> HistoryModel {
        let now = Self.now
        return HistoryModel(store: store, now: { now }, calendar: Self.calendar, locale: Locale(identifier: "en_US"))
    }

    @Test func groupsByDayWithReadableTitles() async {
        let model = makeModel(FakeHistory(Self.sample))
        await model.load()
        #expect(model.isLoaded)
        #expect(model.days.map(\.title) == ["Today", "Yesterday", "Friday, November 20", "Tuesday, October 21, 2025"])
        #expect(model.days[0].rows.map(\.id) == [1, 2])
        #expect(model.days[0].rows[1].title == "b.example/page", "untitled rows show the address")
        #expect(model.days[0].rows[0].address == "a.example/page")
    }

    @Test func searchWaitsForTypingToPause() async throws {
        let store = FakeHistory(Self.sample)
        let model = makeModel(store)
        await model.load()
        model.query = "g"
        model.query = "ga"
        model.query = "gam"
        await model.searchSettled()
        #expect(await store.queries == ["", "gam"])
        #expect(model.days.flatMap(\.rows).map(\.id) == [3])
    }

    @Test func emptySearchResultIsEmpty() async throws {
        let model = makeModel(FakeHistory(Self.sample))
        await model.load()
        model.query = "zzz"
        await model.searchSettled()
        #expect(model.isEmpty)
    }

    @Test func deleteRemovesEveryRowForThePage() async {
        var again = Self.visit(9, "a.example", "Alpha", hoursAgo: 30)
        again.id = 9
        let store = FakeHistory(Self.sample + [again])
        let model = makeModel(store)
        await model.load()
        let row = model.days[0].rows[0]
        await model.delete(row)
        #expect(!model.days.flatMap(\.rows).contains { $0.url == row.url })
        #expect(await store.visits.count == 4)
    }

    @Test func aLoadStartedBeforeADeleteCannotBringTheRowBack() async throws {
        let store = GatedHistory(Self.sample)
        let model = makeModel(store)
        await model.load()
        let row = model.days[0].rows[0]
        await store.arm()
        let slowLoad = Task { await model.load() }
        while await !store.isWaiting { await Task.yield() }
        // The stale read lands while the delete is still in the store.
        await store.armDelete()
        let deleting = Task { await model.delete(row) }
        while await !store.isDeleteWaiting { await Task.yield() }
        await store.release()
        await slowLoad.value
        #expect(!model.days.flatMap(\.rows).contains { $0.url == row.url })
        await store.releaseDelete()
        await deleting.value
        #expect(!model.days.flatMap(\.rows).contains { $0.url == row.url })
    }

    @Test func anOldSearchCannotReplaceANewerOne() async throws {
        let store = GatedHistory(Self.sample)
        let model = makeModel(store)
        await store.arm()
        let slowLoad = Task { await model.load() }
        while await !store.isWaiting { await Task.yield() }
        model.query = "Gamma"
        // The old read lands during the search pause, or (on a loaded Mac, where the pause can
        // end first) after the new search: either way it is dropped. Only Gamma's row, or none
        // yet, may show; never the old query's rows.
        await store.release()
        await slowLoad.value
        #expect(model.days.flatMap(\.rows).allSatisfy { $0.id == 3 }, "the old results are not shown for the new query")
        await model.searchSettled()
        #expect(model.days.flatMap(\.rows).map(\.id) == [3])
    }

    @Test func failedReadShowsTryAgainNotTheEmptyState() async {
        let store = FakeHistory(Self.sample)
        let model = makeModel(store)
        await store.failNextReadCall()
        await model.load()
        #expect(model.loadFailed)
        #expect(model.isLoaded)
        #expect(model.errorMessage == nil, "a failed read is shown in place, not as an alert")
        #expect(model.hasHistory, "a failed read doesn't prove history is empty")
        await model.load()
        #expect(!model.loadFailed)
        await store.failNextReadCall()
        await model.load()
        #expect(model.days.isEmpty, "stale rows don't stay under the failure")
        await model.load()
        #expect(!model.loadFailed, "Try Again clears it")
        #expect(model.days.flatMap(\.rows).count == 5)
    }

    @Test func clearDimsOnlyWhenHistoryItselfIsEmpty() async throws {
        let model = makeModel(FakeHistory(Self.sample))
        await model.load()
        #expect(model.hasHistory)
        model.query = "nothing matches this"
        await model.searchSettled()
        #expect(model.isEmpty)
        #expect(model.hasHistory, "a search with no results keeps Clear")

        let empty = makeModel(FakeHistory([]))
        await empty.load()
        #expect(!empty.hasHistory)
        empty.query = "Alpha"
        await empty.searchSettled()
        #expect(!empty.hasHistory, "typing a search into empty history doesn't enable Clear")

        await model.clear(.all)
        #expect(!model.hasHistory)
    }

    @Test func clearDimsWhenASearchedDeleteEmptiesHistory() async throws {
        let store = FakeHistory([Self.visit(1, "a.example", "Alpha", hoursAgo: 0.5)])
        let model = makeModel(store)
        await model.load()
        model.query = "Alpha"
        await model.searchSettled()
        await model.delete(model.days[0].rows[0])
        #expect(!model.hasHistory, "the last visit went while a search was typed")
    }

    @Test func clearDimsWhenTodaysClearEmptiesHistoryUnderASearch() async throws {
        let model = makeModel(FakeHistory([Self.visit(1, "a.example", "Alpha", hoursAgo: 0.5)]))
        await model.load()
        model.query = "Alpha"
        await model.searchSettled()
        await model.clear(.today)
        #expect(!model.hasHistory)
    }

    @Test func failedDeleteReloadsAndShowsAMessage() async {
        let store = FakeHistory(Self.sample)
        let model = makeModel(store)
        await model.load()
        await store.failNextCall()
        await model.delete(model.days[0].rows[0])
        #expect(model.errorMessage != nil)
        #expect(model.days.flatMap(\.rows).count == 5, "the row comes back")
    }

    @Test(arguments: [
        (HistoryClearRange.lastHour, 4),
        (.today, 3),
        (.all, 0),
    ])
    func clearRanges(range: HistoryClearRange, remaining: Int) async {
        let store = FakeHistory(Self.sample)
        let model = makeModel(store)
        await model.load()
        await model.clear(range)
        #expect(model.days.flatMap(\.rows).count == remaining)
        #expect(await store.clearedSince == [range.start(now: Self.now, calendar: Self.calendar)])
    }

    @Test func rangeStarts() {
        #expect(HistoryClearRange.lastHour.start(now: Self.now, calendar: Self.calendar) == Self.now.addingTimeInterval(-3600))
        #expect(HistoryClearRange.today.start(now: Self.now, calendar: Self.calendar) == Self.calendar.startOfDay(for: Self.now))
        #expect(HistoryClearRange.all.start(now: Self.now, calendar: Self.calendar) == nil)
    }

    @Test func loadsMoreWhenTheLastRowAppears() async throws {
        let many = (0..<(FixedChoices.historyPageSize + 10)).map {
            Self.visit(Int64($0 + 1), "p\($0).example", "Page \($0)", hoursAgo: Double($0) / 60)
        }
        let store = FakeHistory(many)
        let model = makeModel(store)
        await model.load()
        #expect(model.days.flatMap(\.rows).count == FixedChoices.historyPageSize)
        model.rowAppeared(model.days.first!.rows.first!)
        #expect(await store.queries.count == 1, "only the last row loads more")
        model.rowAppeared(model.days.last!.rows.last!)
        // The page load's own end, not 100 ms: a loaded Mac took longer (4 of 12 full runs).
        await model.searchSettled()
        #expect(model.days.flatMap(\.rows).count == many.count)
    }

    @Test func incrementalPaginationMatchesFullGroupingAcrossDaysAndPrefixShifts() async throws {
        // Span multiple days with the first page boundary landing mid-day so page 2 merges into
        // the last existing day and also appends subsequent days.
        let page = FixedChoices.historyPageSize
        let total = page * 2 + 15
        let many = (0..<total).map { i in
            Self.visit(Int64(i + 1), "p\(i).example", i % 5 == 0 ? nil : "Page \(i)", hoursAgo: Double(i) * 0.4)
        }
        let store = FakeHistory(many)
        let model = makeModel(store)
        await model.load()
        #expect(model.days.flatMap(\.rows).count == page)

        // Page 2 (incremental append)
        model.rowAppeared(model.days.last!.rows.last!)
        await model.searchSettled()
        #expect(model.days.flatMap(\.rows).count == page * 2)
        let expectedTwoPages = await HistoryModel.group(
            Array(many.prefix(page * 2)), now: Self.now, calendar: Self.calendar, locale: Locale(identifier: "en_US")
        )
        #expect(model.days == expectedTwoPages)

        // Page 3 (incremental append to end)
        model.rowAppeared(model.days.last!.rows.last!)
        await model.searchSettled()
        let expectedAll = await HistoryModel.group(
            many, now: Self.now, calendar: Self.calendar, locale: Locale(identifier: "en_US")
        )
        #expect(model.days == expectedAll)

        // Prefix shift: a brand-new visit arrives at the top before page 2 loads -> falls back cleanly.
        let shifted = Array(many.prefix(page + 10))
        let shiftStore = FakeHistory(shifted)
        let shiftModel = makeModel(shiftStore)
        await shiftModel.load()
        let newest = Self.visit(9999, "fresh.example", "Fresh", hoursAgo: 0)
        await shiftStore.prepend(newest)
        shiftModel.rowAppeared(shiftModel.days.last!.rows.last!)
        await shiftModel.searchSettled()
        let expectedShifted = await HistoryModel.group(
            [newest] + shifted, now: Self.now, calendar: Self.calendar, locale: Locale(identifier: "en_US")
        )
        #expect(shiftModel.days == expectedShifted)
    }

    @Test func groupsVisitsAcrossDSTBoundaries() async throws {
        // New York fall-back (2026-11-01, 25-hour day) and spring-forward (2026-03-08, 23-hour day).
        let cal = Self.calendar
        let nov2 = try #require(cal.date(from: DateComponents(year: 2026, month: 11, day: 2, hour: 12)))
        func makeVisit(_ id: Int64, _ host: String, _ title: String, _ date: Date) -> HistoryVisit {
            var v = HistoryVisit(url: URL(string: "https://\(host)")!, title: title, visitedAt: date)
            v.id = id
            return v
        }
        let visits: [HistoryVisit] = [
            makeVisit(1, "a.example", "Nov 2", nov2),
            makeVisit(2, "b.example", "Nov 1 late", try #require(cal.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 23, minute: 30)))),
            makeVisit(3, "c.example", "Nov 1 early", try #require(cal.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 0, minute: 30)))),
            makeVisit(4, "d.example", "Oct 31", try #require(cal.date(from: DateComponents(year: 2026, month: 10, day: 31, hour: 23, minute: 59)))),
            makeVisit(5, "e.example", "Mar 8 late", try #require(cal.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 23, minute: 30)))),
            makeVisit(6, "f.example", "Mar 8 early", try #require(cal.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 0, minute: 30)))),
            makeVisit(7, "g.example", "Mar 7", try #require(cal.date(from: DateComponents(year: 2026, month: 3, day: 7, hour: 23, minute: 59)))),
        ]
        let grouped = await HistoryModel.group(visits, now: nov2, calendar: cal, locale: Locale(identifier: "en_US"))
        #expect(grouped.map { $0.rows.map(\.id) } == [[1], [2, 3], [4], [5, 6], [7]])
    }

    @Test func paginationInvalidatesOnInPlaceTitleUpdateAndInteriorReplacement() async throws {
        let page = FixedChoices.historyPageSize
        let total = page + 15
        let many = (0..<total).map { i in
            Self.visit(Int64(i + 1), "p\(i).example", i == 10 ? nil : "Page \(i)", hoursAgo: Double(i) * 0.4)
        }

        // Case 1: In-place title update on an interior visit with unchanged head/tail boundaries.
        let titleStore = FakeHistory(many)
        let titleModel = makeModel(titleStore)
        await titleModel.load()
        #expect(titleModel.days.flatMap(\.rows).first { $0.id == 11 }?.title == "p10.example/page")
        await titleStore.updateTitle(id: 11, to: "Delayed Title")
        titleModel.rowAppeared(titleModel.days.last!.rows.last!)
        await titleModel.searchSettled()
        let expectedUpdated = await HistoryModel.group(
            await titleStore.visits, now: Self.now, calendar: Self.calendar, locale: Locale(identifier: "en_US")
        )
        #expect(titleModel.days.flatMap(\.rows).first { $0.id == 11 }?.title == "Delayed Title")
        #expect(titleModel.days == expectedUpdated)

        // Case 2: Equal-count final page with an in-place title update must not take the unchanged fast path.
        let exactPage = Array(many.prefix(page))
        let finalPageStore = FakeHistory(exactPage)
        let finalPageModel = makeModel(finalPageStore)
        await finalPageModel.load()
        await finalPageStore.updateTitle(id: 11, to: "Final Page Title")
        finalPageModel.rowAppeared(finalPageModel.days.last!.rows.last!)
        await finalPageModel.searchSettled()
        #expect(finalPageModel.days.flatMap(\.rows).first { $0.id == 11 }?.title == "Final Page Title")

        // Case 3: Interior deletion + insertion with identical head and tail boundaries.
        let replaceStore = FakeHistory(many)
        let replaceModel = makeModel(replaceStore)
        await replaceModel.load()
        let replacement = Self.visit(9000, "replacement.example", "Replacement", hoursAgo: Double(15) * 0.4)
        await replaceStore.replaceVisit(at: 15, with: replacement)
        replaceModel.rowAppeared(replaceModel.days.last!.rows.last!)
        await replaceModel.searchSettled()
        let expectedReplaced = await HistoryModel.group(
            await replaceStore.visits, now: Self.now, calendar: Self.calendar, locale: Locale(identifier: "en_US")
        )
        #expect(!replaceModel.days.flatMap(\.rows).contains { $0.id == 16 })
        #expect(replaceModel.days.flatMap(\.rows).contains { $0.id == 9000 })
        #expect(replaceModel.days == expectedReplaced)
    }

    @Test func paginationInvalidatesOnTimeZoneAndLocaleChanges() async throws {
        let page = FixedChoices.historyPageSize
        let now = Self.now // Winter: America/New_York (UTC-5) and America/Lima (UTC-5) share today's startOfDay.
        var nyCalendar = Calendar(identifier: .gregorian)
        nyCalendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        var limaCalendar = Calendar(identifier: .gregorian)
        limaCalendar.timeZone = try #require(TimeZone(identifier: "America/Lima"))
        #expect(nyCalendar.startOfDay(for: now) == limaCalendar.startOfDay(for: now))

        // 2026-07-15 04:30 UTC: July 15 00:30 EDT in New York, July 14 23:30 PET in Lima.
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try #require(TimeZone(identifier: "UTC"))
        let summerUTC = try #require(utc.date(from: DateComponents(year: 2026, month: 7, day: 15, hour: 4, minute: 30)))

        var visits: [HistoryVisit] = (0..<(page - 1)).map { i in
            Self.visit(Int64(i + 1), "p\(i).example", "Page \(i)", hoursAgo: Double(i) * 0.5)
        }
        var summerVisit = HistoryVisit(url: URL(string: "https://summer.example/article")!, title: "Summer", visitedAt: summerUTC)
        summerVisit.id = Int64(page)
        visits.append(summerVisit)
        for i in 0..<10 {
            var older = HistoryVisit(
                url: URL(string: "https://old\(i).example/")!,
                title: "Old \(i)",
                visitedAt: summerUTC.addingTimeInterval(-Double(i + 1) * 3600 * 12)
            )
            older.id = Int64(page + 1 + i)
            visits.append(older)
        }

        // Time zone switch (New York -> Lima) between page 1 and page 2 must regroup summer visits.
        var activeCalendar = nyCalendar
        var activeLocale = Locale(identifier: "en_US")
        let tzStore = FakeHistory(visits)
        let tzModel = HistoryModel(
            store: tzStore,
            now: { now },
            calendarProvider: { activeCalendar },
            localeProvider: { activeLocale }
        )
        await tzModel.load()
        let nySummerDay = try #require(tzModel.days.first { $0.rows.contains { $0.id == summerVisit.id } })
        #expect(nySummerDay.id == nyCalendar.startOfDay(for: summerUTC))

        activeCalendar = limaCalendar
        tzModel.rowAppeared(tzModel.days.last!.rows.last!)
        await tzModel.searchSettled()
        let expectedLima = await HistoryModel.group(visits, now: now, calendar: limaCalendar, locale: activeLocale)
        #expect(tzModel.days == expectedLima)
        let limaSummerDay = try #require(tzModel.days.first { $0.rows.contains { $0.id == summerVisit.id } })
        #expect(limaSummerDay.id == limaCalendar.startOfDay(for: summerUTC))
        #expect(limaSummerDay.id != nySummerDay.id)

        // Locale switch (en_US -> fr_FR) between page 1 and page 2 must reformat existing section titles.
        activeCalendar = nyCalendar
        activeLocale = Locale(identifier: "en_US")
        let localeStore = FakeHistory(visits)
        let localeModel = HistoryModel(
            store: localeStore,
            now: { now },
            calendarProvider: { activeCalendar },
            localeProvider: { activeLocale }
        )
        await localeModel.load()
        #expect(localeModel.days.contains { $0.title.contains("July") })

        activeLocale = Locale(identifier: "fr_FR")
        localeModel.rowAppeared(localeModel.days.last!.rows.last!)
        await localeModel.searchSettled()
        let expectedFrench = await HistoryModel.group(visits, now: now, calendar: nyCalendar, locale: activeLocale)
        #expect(localeModel.days == expectedFrench)
        #expect(!localeModel.days.contains { $0.title.contains("July") })
    }
}

@MainActor
@Suite struct FavoritesModelTests {
    let database: AppDatabase

    init() async throws {
        database = try AppDatabase.inMemory()
        for name in ["a", "b", "c", "d", "e"] {
            try await database.addFavorite(url: URL(string: "https://\(name).example/")!, title: name.uppercased())
        }
    }

    func titles(_ model: FavoritesModel) -> [String] {
        model.favorites.map(FavoritesModel.displayTitle)
    }

    func storedTitles() async throws -> [String] {
        try await database.favorites().map { $0.title ?? "" }
    }

    @Test(arguments: [
        ([0], 3, ["B", "C", "A", "D", "E"]),
        ([4], 0, ["E", "A", "B", "C", "D"]),
        ([1, 3], 5, ["A", "C", "E", "B", "D"]),
        ([2], 2, ["A", "B", "C", "D", "E"]),
    ])
    func moveMatchesTheStore(source: [Int], destination: Int, expected: [String]) async throws {
        let model = FavoritesModel(store: database)
        await model.load()
        model.move(fromOffsets: IndexSet(source), toOffset: destination)
        #expect(titles(model) == expected)
        await model.waitForSaves()
        #expect(try await storedTitles() == expected)
    }

    @Test func renameAndDelete() async throws {
        let model = FavoritesModel(store: database)
        await model.load()
        model.rename(model.favorites[1], to: "  Bravo ")
        model.rename(model.favorites[2], to: "   ")
        model.delete(atOffsets: IndexSet([0, 4]))
        #expect(titles(model) == ["Bravo", "C", "D"])
        await model.waitForSaves()
        #expect(try await storedTitles() == ["Bravo", "C", "D"])
        #expect(try await database.favorites().map(\.position) == [0, 1, 2])
    }

    @Test func untitledFavoriteShowsItsAddress() async throws {
        try await database.addFavorite(url: URL(string: "https://www.example.com/start/")!, title: nil)
        let model = FavoritesModel(store: database)
        await model.load()
        #expect(titles(model).last == "example.com/start")
    }

    @Test func aLoadWaitsForWritesStillRunning() async throws {
        let model = FavoritesModel(store: SlowFavorites(database: database))
        await model.load()
        model.rename(model.favorites[0], to: "Alpha")
        await model.load()
        #expect(titles(model).first == "Alpha")
    }

    @Test func failedReadShowsTryAgainNotTheEmptyState() async {
        let store = FlakyFavorites(database: database)
        let model = FavoritesModel(store: store)
        await model.load()
        #expect(model.loadFailed)
        #expect(model.errorMessage == nil)
        await model.load()
        #expect(!model.loadFailed, "Try Again clears it")
        #expect(titles(model) == ["A", "B", "C", "D", "E"])
    }

    @Test func failedReloadReplacesTheListShown() async {
        let store = FlakyFavorites(database: database, failFirst: false)
        let model = FavoritesModel(store: store)
        await model.load()
        #expect(titles(model).count == 5)
        await store.failNextRead()
        await model.load()
        #expect(model.loadFailed)
        #expect(model.favorites.isEmpty, "stale favorites don't stay under the failure")
    }

    @Test func failedWriteReloadsFromTheStore() async throws {
        let model = FavoritesModel(store: FailingFavorites(database: database))
        await model.load()
        model.delete(atOffsets: IndexSet([0]))
        await model.waitForSaves()
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.errorMessage != nil)
        #expect(titles(model) == ["A", "B", "C", "D", "E"])
    }
}

/// Favorites in a real database whose writes take a while.
struct SlowFavorites: FavoritesStoring {
    let database: AppDatabase
    func favorites() async throws -> [Favorite] { try await database.favorites() }
    func renameFavorite(id: Int64, title: String) async throws {
        try await Task.sleep(for: .milliseconds(50))
        try await database.renameFavorite(id: id, title: title)
    }
    func removeFavorite(id: Int64) async throws { try await database.removeFavorite(id: id) }
    func moveFavorite(id: Int64, to index: Int) async throws { try await database.moveFavorite(id: id, to: index) }
}

/// Favorites whose next read fails (the first one, unless told otherwise).
actor FlakyFavorites: FavoritesStoring {
    let database: AppDatabase
    private var failNext: Bool
    init(database: AppDatabase, failFirst: Bool = true) {
        self.database = database
        failNext = failFirst
    }
    func failNextRead() { failNext = true }
    func favorites() async throws -> [Favorite] {
        if failNext { failNext = false; throw URLError(.cannotOpenFile) }
        return try await database.favorites()
    }
    func renameFavorite(id: Int64, title: String) async throws {}
    func removeFavorite(id: Int64) async throws {}
    func moveFavorite(id: Int64, to index: Int) async throws {}
}

struct FailingFavorites: FavoritesStoring {
    let database: AppDatabase
    func favorites() async throws -> [Favorite] { try await database.favorites() }
    func renameFavorite(id: Int64, title: String) async throws { throw URLError(.unknown) }
    func removeFavorite(id: Int64) async throws { throw URLError(.unknown) }
    func moveFavorite(id: Int64, to index: Int) async throws { throw URLError(.unknown) }
}
