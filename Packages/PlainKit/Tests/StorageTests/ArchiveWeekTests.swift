import BrowserCore
import Foundation
import PlainSQLite
@testable import Storage
import Testing

/// `v21.archiveOneWeek`, the owner's one-time reset of Archive Tabs (docs/decisions.md, "Archive
/// after a week, for everyone"): once per database, before anything reads the settings, and never
/// over a choice made after it.
@Suite struct ArchiveWeekTests {
    private static let step = "v21.archiveOneWeek"
    /// The last migration 1.0 shipped with.
    private static let lastOf10 = "v19.downloadFileNumber"

    /// A database file as 1.0 leaves it: its migrations, then `rows` in `setting`. The folder is
    /// removed when the test ends.
    private final class Install {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-archive-week-\(UUID().uuidString)")
        var url: URL { folder.appending(path: "Plain.sqlite") }

        init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: folder) }

        func seed10(_ rows: [String: String]) throws {
            let pool = try DatabasePool(path: url.path, label: "seed", prepare: HarnessBackend.prepare())
            try AppDatabase.migrator.migrate(pool, upTo: ArchiveWeekTests.lastOf10)
            try pool.bootstrapWrite { db in
                for (key, value) in rows {
                    try db.execute(sql: "INSERT INTO setting (key, value) VALUES (?, ?)", arguments: [key, value])
                }
            }
        }

        /// What every start of the app does.
        func start() async throws -> AppDatabase { try await AppDatabase.openWithoutBackgroundWork(at: url) }
    }

    @Test(arguments: ArchiveAfter.allCases)
    func everyChoiceSavedBy10BecomesAWeek(_ old: ArchiveAfter) async throws {
        let install = try Install()
        try install.seed10([
            "searchEngine": "kagi", "tabLayout": "right", "archiveAfter": old.rawValue, "appearance": "dark",
            "pageAppearance": "light", "archiveDayApplied": "1",
        ])
        // Only the archive choice changes.
        let expected = BrowserSettings(
            searchEngine: .kagi, tabLayout: .right, archiveAfter: .oneWeek, appearance: .dark, pageAppearance: .light)
        #expect(try await install.start().settings() == expected)
    }

    /// Chosen after the reset, every value stays over many starts.
    @Test(arguments: ArchiveAfter.allCases)
    func aLaterChoiceStaysOverManyStarts(_ choice: ArchiveAfter) async throws {
        let install = try Install()
        try install.seed10(["archiveAfter": "oneDay", "archiveDayApplied": "1"])
        _ = try await install.start().updateSettings { $0.archiveAfter = choice }
        for _ in 0 ..< 10 {
            #expect(try await install.start().settings().archiveAfter == choice)
        }
    }

    /// Later updates bring migrations of their own: none runs the reset again.
    @Test(arguments: ArchiveAfter.allCases)
    func aLaterChoiceStaysOverLaterMigrations(_ choice: ArchiveAfter) async throws {
        let install = try Install()
        try install.seed10(["archiveAfter": "never", "archiveDayApplied": "1"])
        let database = try await install.start()
        _ = try await database.updateSettings { $0.archiveAfter = choice }
        var later = AppDatabase.migrator
        for version in 9_001 ... 9_003 {
            later.registerMigration("v\(version).madeUp") { db in try db.execute(sql: "CREATE TABLE madeUp\(version) (id INTEGER)") }
            let migrator = later
            try migrator.migrate(database.writer)
            #expect(try await database.settings().archiveAfter == choice)
        }
        // And back on a build that does not know them.
        #expect(try await install.start().settings().archiveAfter == choice)
    }

    @Test func aPersonWhoNeverChoosesStaysAtAWeek() async throws {
        let updated = try Install(), new = try Install()
        try updated.seed10([:])
        for install in [updated, new] {
            for _ in 0 ..< 5 {
                #expect(try await install.start().settings().archiveAfter == .oneWeek)
            }
            // Saving another setting keeps it there too.
            _ = try await install.start().updateSettings { $0.appearance = .dark }
            #expect(try await install.start().settings().archiveAfter == .oneWeek)
        }
    }

    @Test(arguments: ArchiveAfter.allCases)
    func aNewInstallsChoiceStays(_ choice: ArchiveAfter) async throws {
        let install = try Install()
        _ = try await install.start().updateSettings { $0.archiveAfter = choice }
        for _ in 0 ..< 3 { #expect(try await install.start().settings().archiveAfter == choice) }
    }

    /// A kill in the middle leaves neither the value nor the step's record; the next start does both.
    @Test func aStepCutShortLeavesNothingAndRunsAtTheNextStart() async throws {
        let install = try Install()
        try install.seed10(["archiveAfter": "oneDay", "archiveDayApplied": "1"])
        let pool = try DatabasePool(path: install.url.path, label: "cut", prepare: HarnessBackend.prepare())
        try pool.bootstrapWrite { db in
            try db.execute(sql: """
                CREATE TRIGGER cut BEFORE INSERT ON grdb_migrations WHEN new.identifier = '\(Self.step)'
                BEGIN SELECT RAISE(ABORT, 'killed'); END
                """)
        }
        await #expect(throws: (any Error).self) { try await install.start() }
        let (value, applied) = try pool.bootstrapRead { db in
            (try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key = 'archiveAfter'"),
             try AppDatabase.migrator.appliedMigrations(db))
        }
        #expect(value == "oneDay" && !applied.contains(Self.step))
        try pool.bootstrapWrite { db in try db.execute(sql: "DROP TRIGGER cut") }
        #expect(try await install.start().settings().archiveAfter == .oneWeek)
    }

    /// 1.0 put back over this version: its one-time change (One Week to One Day, unless
    /// `archiveDayApplied` is there) finds its mark, so a week is still a week after the next update.
    @Test func a10PutBackDoesNotTurnTheWeekIntoADay() async throws {
        let install = try Install()
        let database = try await install.start()
        // 1.0's `applyArchiveDay`, as it shipped.
        try await database.writer.write { db in
            guard try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key = 'archiveDayApplied'") == nil else { return }
            try db.execute(sql: "UPDATE setting SET value = 'oneDay' WHERE key = 'archiveAfter' AND value = 'oneWeek'")
        }
        // 1.0 reads the saved row; without one its own default, a day, would apply.
        let saved = try await database.writer.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key = 'archiveAfter'")
        }
        #expect(saved == "oneWeek")
        #expect(try await install.start().settings().archiveAfter == .oneWeek)
    }
}
