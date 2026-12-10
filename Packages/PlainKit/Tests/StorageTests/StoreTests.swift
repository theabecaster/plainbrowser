import BrowserCore
import Foundation
import PlainSQLite
@testable import Storage
import Testing

@Suite struct FavoritesTests {
    @Test func addIsOrderedAndIdempotent() async throws {
        let database = try AppDatabase.inMemory()
        let a = try await database.addFavorite(url: URL(string: "https://a.example")!, title: "A")
        try await database.addFavorite(url: URL(string: "https://b.example")!, title: "B")
        let again = try await database.addFavorite(url: URL(string: "https://a.example")!, title: "A2")
        #expect(again == a)
        #expect(try await database.favorites().map(\.title) == ["A", "B"])
        #expect(try await database.favorites().map(\.position) == [0, 1])
    }

    @Test func moveRenameAndRemoveKeepPositionsDense() async throws {
        let database = try AppDatabase.inMemory()
        var ids: [Int64] = []
        for name in ["a", "b", "c", "d"] {
            ids.append(try await database.addFavorite(url: URL(string: "https://\(name).example")!, title: name).id!)
        }
        try await database.moveFavorite(id: ids[3], to: 0)
        #expect(try await database.favorites().map(\.title) == ["d", "a", "b", "c"])
        try await database.moveFavorite(id: ids[3], to: 99)
        #expect(try await database.favorites().map(\.title) == ["a", "b", "c", "d"])
        try await database.removeFavorite(id: ids[1])
        try await database.renameFavorite(id: ids[2], title: "C")
        let favorites = try await database.favorites()
        #expect(favorites.map(\.title) == ["a", "C", "d"])
        #expect(favorites.map(\.position) == [0, 1, 2])
    }

    @Test func addressBarCandidatesIncludeMatchingFavoritesWithFrecency() async throws {
        let database = try AppDatabase.inMemory()
        try await database.addFavorite(url: URL(string: "https://news.example/")!, title: "Morning Café")
        try await database.addFavorite(url: URL(string: "https://other.example/")!, title: "Other")
        try await database.record(visit("https://news.example/", "News"))

        let candidates = try await database.addressBarCandidates(for: "cafe morn")
        #expect(candidates.favorites.map(\.url.host) == ["news.example"])
        #expect(candidates.favorites.first?.isFavorite == true)
        #expect(candidates.favorites.first?.frecency != nil)
        #expect(candidates.history.isEmpty)

        // One letter matches the start of the address only, never title words.
        #expect(try await database.addressBarCandidates(for: "m").favorites.isEmpty)
        #expect(try await database.addressBarCandidates(for: "N").favorites.map(\.url.host) == ["news.example"])

        let byAddress = try await database.addressBarCandidates(for: "news")
        #expect(byAddress.favorites.count == 1)
        #expect(byAddress.history.map(\.url.host) == ["news.example"])
    }
}

@Suite struct FaviconTests {
    @Test func saveFetchAndPrune() async throws {
        let database = try AppDatabase.inMemory()
        try await database.saveFavicon(Favicon(host: "Apple.com", data: Data([1, 2]), updatedAt: t0))
        try await database.saveFavicon(Favicon(host: "old.example", data: Data([3]), updatedAt: t0.addingTimeInterval(-100)))
        #expect(try await database.favicon(forHost: "APPLE.COM")?.data == Data([1, 2]))

        try await database.saveFavicon(Favicon(host: "apple.com", data: Data([9]), updatedAt: t0))
        #expect(try await database.favicon(forHost: "apple.com")?.data == Data([9]))

        try await database.removeFavicons(updatedBefore: t0.addingTimeInterval(-50))
        #expect(try await database.favicon(forHost: "old.example") == nil)
        try await database.clearFavicons()
        #expect(try await database.favicon(forHost: "apple.com") == nil)
    }
}

@Suite struct SettingsStoreTests {
    @Test func freshDatabaseHasDefaults() async throws {
        let database = try AppDatabase.inMemory()
        #expect(try await database.settings() == .defaults)
        #expect(try await database.savedCustomSearchEngine() == nil)
    }

    private func storedArchive(_ database: AppDatabase) async throws -> (value: String?, marker: String?) {
        try await database.writer.read { db in
            (try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key = 'archiveAfter'"),
             try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key = 'archiveDayApplied'"))
        }
    }

    private func seed(_ database: AppDatabase, _ value: String) async throws {
        try await database.writer.write { db in
            try db.execute(sql: "INSERT INTO setting (key, value) VALUES ('archiveAfter', ?)", arguments: [value])
        }
    }

    @Test func savedWeekBecomesDayOnce() async throws {
        let database = try AppDatabase.inMemory()
        try await seed(database, "oneWeek")
        #expect(try await database.applyArchiveDayOnce())
        #expect(try await database.settings().archiveAfter == .oneDay)
        #expect(try await storedArchive(database).marker == "1")
        #expect(try await !database.applyArchiveDayOnce(), "a second launch does nothing")
    }

    @Test func otherSavedValuesAreNotTouched() async throws {
        for value in ["twelveHours", "oneDay", "never"] {
            let database = try AppDatabase.inMemory()
            try await seed(database, value)
            #expect(try await !database.applyArchiveDayOnce())
            #expect(try await storedArchive(database).value == value)
            #expect(try await storedArchive(database).marker == "1")
        }
    }

    @Test func unsetStaysUnsetAndReadsAsTheDayDefault() async throws {
        let database = try AppDatabase.inMemory()
        #expect(try await !database.applyArchiveDayOnce())
        #expect(try await storedArchive(database).value == nil, "nothing is written for the setting")
        #expect(try await database.settings().archiveAfter == .oneDay)
    }

    @Test func aWeekPickedAfterTheChangeKeepsAcrossLaunches() async throws {
        let database = try AppDatabase.inMemory()
        try await seed(database, "oneWeek")
        try await database.applyArchiveDayOnce()
        _ = try await database.updateSettings { $0.archiveAfter = .oneWeek }
        #expect(try await !database.applyArchiveDayOnce())
        #expect(try await database.settings().archiveAfter == .oneWeek)
        // A fresh install picks it too, before or after its first launch.
        let fresh = try AppDatabase.inMemory()
        try await fresh.applyArchiveDayOnce()
        _ = try await fresh.updateSettings { $0.archiveAfter = .oneWeek }
        try await fresh.applyArchiveDayOnce()
        #expect(try await fresh.settings().archiveAfter == .oneWeek)
    }

    /// The launch change failed once, then the user picked One Week: the pick wins, the change
    /// never runs over it later.
    @Test func aPickBeforeAFailedChangeLandsIsNotChangedLater() async throws {
        let database = try AppDatabase.inMemory()
        try await seed(database, "oneWeek")
        _ = try await database.updateSettings { $0.archiveAfter = .oneWeek }
        #expect(try await !database.applyArchiveDayOnce())
        #expect(try await database.settings().archiveAfter == .oneWeek)
    }

    /// A kill between the value and the marker leaves neither: the value and the marker are one
    /// transaction, so the next launch starts from the saved week again.
    @Test func aWriteThatFailsMidwayLeavesNeitherTheValueNorTheMarker() async throws {
        let database = try AppDatabase.inMemory()
        try await seed(database, "oneWeek")
        try await database.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER failMarker BEFORE INSERT ON setting WHEN new.key = 'archiveDayApplied'
                BEGIN SELECT RAISE(ABORT, 'killed'); END
                """)
        }
        await #expect(throws: (any Error).self) { try await database.applyArchiveDayOnce() }
        let midway = try await storedArchive(database)
        #expect(midway.value == "oneWeek" && midway.marker == nil)
        try await database.writer.write { db in try db.execute(sql: "DROP TRIGGER failMarker") }
        #expect(try await database.applyArchiveDayOnce())
        #expect(try await database.settings().archiveAfter == .oneDay)
    }

    @Test func archiveDefaultIsOneDayAndAChosenValueKeeps() async throws {
        #expect(BrowserSettings.defaults.archiveAfter == .oneDay)
        let database = try AppDatabase.inMemory()
        #expect(try await database.settings().archiveAfter == .oneDay)
        try await database.saveSettings(BrowserSettings(searchEngine: .google, tabLayout: .above, archiveAfter: .oneWeek))
        #expect(try await database.settings().archiveAfter == .oneWeek)
        _ = try await database.updateSettings { $0.tabLayout = .left }
        #expect(try await database.settings().archiveAfter == .oneWeek)
    }

    @Test func settingsRoundTrip() async throws {
        let database = try AppDatabase.inMemory()
        let settings = BrowserSettings(searchEngine: .kagi, tabLayout: .right, archiveAfter: .never, appearance: .dark, pageAppearance: .light)
        try await database.saveSettings(settings)
        #expect(try await database.settings() == settings)
    }

    /// No page appearance until the user chooses one, upgraders too; a choice comes back, and an
    /// undone first pick clears it again.
    @Test func pageAppearanceStartsUnchosenAndIsRemembered() async throws {
        let database = try AppDatabase.inMemory()
        #expect(try await database.settings().pageAppearance == nil)
        var settings = BrowserSettings.defaults
        settings.pageAppearance = .dark
        try await database.saveSettings(settings)
        #expect(try await database.settings().pageAppearance == .dark)
        settings.pageAppearance = nil
        try await database.saveSettings(settings)
        #expect(try await database.settings().pageAppearance == nil)
    }

    @Test func customEngineIsKeptAfterSwitchingAway() async throws {
        let database = try AppDatabase.inMemory()
        let custom = try SearchEngine.custom(name: "Wiki", template: "https://en.wikipedia.org/w/index.php?search=%s")
        try await database.saveSettings(BrowserSettings(searchEngine: custom, tabLayout: .left, archiveAfter: .oneDay))
        #expect(try await database.settings().searchEngine == custom)

        try await database.saveSettings(.defaults)
        #expect(try await database.settings().searchEngine == .google)
        #expect(try await database.savedCustomSearchEngine() == custom)
    }

    @Test func unknownStoredValuesFallBackToDefaults() async throws {
        let database = try AppDatabase.inMemory()
        try await database.writer.write { db in
            try db.execute(sql: """
                INSERT INTO setting (key, value) VALUES
                ('searchEngine', 'altavista'), ('tabLayout', 'ribbon'), ('archiveAfter', 'fortnight'), ('appearance', 'sepia')
                """)
        }
        #expect(try await database.settings() == .defaults)

        try await database.writer.write { db in
            try db.execute(sql: """
                UPDATE setting SET value = 'custom' WHERE key = 'searchEngine';
                INSERT INTO setting (key, value) VALUES ('customSearchEngine', '{"name":"Bad","template":"ftp://x/%s"}');
                """)
        }
        #expect(try await database.settings().searchEngine == .google)
    }

    /// Before Above/Left/Right, Tab Layout stored "regular" or "sideTabs".
    @Test func olderTabLayoutValuesMapToTheNewOnes() async throws {
        let database = try AppDatabase.inMemory()
        try await database.writer.write { db in
            try db.execute(sql: "INSERT INTO setting (key, value) VALUES ('tabLayout', 'sideTabs')")
        }
        #expect(try await database.settings().tabLayout == .left)
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE setting SET value = 'regular' WHERE key = 'tabLayout'")
        }
        #expect(try await database.settings().tabLayout == FixedChoices.defaultTabLayout)
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE setting SET value = 'right' WHERE key = 'tabLayout'")
        }
        #expect(try await database.settings().tabLayout == .right)
    }
}
