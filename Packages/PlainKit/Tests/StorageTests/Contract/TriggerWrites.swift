import BrowserCore
import Foundation
import PlainSQLite
@testable import Storage
import Testing

/// Writes through every sync trigger (`SyncSchema.create` and `createPackages`: insert, update and
/// delete on favorites, the reading list, saved packages, history visits, profiles and open tabs) with Storage's own APIs, with sync
/// tracking on. Before each write the outbox is emptied; after it, the marks that trigger makes
/// must be there. Used on files the other library wrote (cross-open, `grdb-removal.md` step 2).
enum TriggerWrites {
    static let date = FixtureContent.date(30_000)

    static func emptyOutbox(_ database: AppDatabase) async throws {
        for change in try await database.syncOutbox() { try await database.markSyncSent(change.entity, revision: change.revision) }
        #expect(try await database.syncOutbox().isEmpty)
    }

    /// Runs `write` on an empty outbox, then expects at least `kinds` marked.
    static func expectMarks(
        _ trigger: String, _ kinds: Set<SyncKind>, _ database: AppDatabase, sourceLocation: SourceLocation = #_sourceLocation,
        _ write: () async throws -> Void
    ) async throws {
        try await emptyOutbox(database)
        try await write()
        let marked = Set(try await database.syncOutbox().map(\.entity.kind))
        #expect(marked.isSuperset(of: kinds), "\(trigger): marked \(marked.map(\.rawValue).sorted())", sourceLocation: sourceLocation)
    }

    /// Every trigger, in turn. Leaves new rows found by "gnu" in history, the reading list,
    /// favorites and archived tabs.
    static func writeEveryTrigger(_ database: AppDatabase, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await database.startSyncTracking(now: date)
        let first = URL(string: "https://gnu-one.example/")!, second = URL(string: "https://gnu-two.example/")!
        var ids: [Int64] = []
        try await expectMarks("sync_favorite_ai", [.favorite, .favoritesOrder], database) {
            ids.append(try #require(try await database.addFavorite(url: first, title: "Gnu fav").id))
            ids.append(try #require(try await database.addFavorite(url: second, title: "Gnu two").id))
        }
        try await expectMarks("sync_favorite_title", [.favorite], database) { try await database.renameFavorite(id: ids[0], title: "Gnu favorite") }
        try await expectMarks("sync_favorite_position", [.favoritesOrder], database) { try await database.moveFavorite(id: ids[1], to: 0) }
        try await expectMarks("sync_favorite_ad", [.favorite, .favoritesOrder], database) { try await database.removeFavorite(id: ids[1]) }

        let readURL = URL(string: "https://gnu-read.example/")!, goneURL = URL(string: "https://gone-read.example/")!
        var readID: Int64 = 0
        try await expectMarks("sync_reading_ai", [.readingItem], database) {
            readID = try #require(try await database.saveForLater(SavedPage(url: readURL, title: "Gnu read"), at: date).id)
            try await database.saveForLater(SavedPage(url: goneURL, title: "Gone read"), at: date)
        }
        try await expectMarks("sync_reading_au", [.readingItem], database) { try await database.setReadingListItemRead(id: readID, at: date) }
        try await expectMarks("sync_reading_ad", [.readingItem], database) { try await database.removeFromReadingList(url: goneURL) }

        var packageID: Int64 = 0
        try await expectMarks("sync_package_ai", [.package], database) {
            packageID = try await database.savePackage(key: "GNU1", code: "GNU1", carrier: .ups, name: "Gnu package", at: date).id
            try await database.savePackage(key: "GONE1", code: "GONE1", carrier: .ups, name: "Gone package", at: date)
        }
        try await expectMarks("sync_package_au", [.package], database) { try await database.setPackageReceived(id: packageID, at: date) }
        try await expectMarks("sync_package_ad", [.package], database) {
            try await database.removePackage(id: try #require(try await database.packages().first(where: { $0.key == "GONE1" })).id)
        }

        let page = URL(string: "https://gnu-page.example/path")!, gonePage = URL(string: "https://gone-page.example/")!
        try await expectMarks("sync_visit_ai", [.historyPage], database) {
            try await database.apply([
                .visit(HistoryVisit(url: page, title: "Gnu page", visitedAt: date)),
                .visit(HistoryVisit(url: gonePage, title: "Gone page", visitedAt: date)),
            ])
        }
        try await expectMarks("sync_visit_title", [.historyPage], database) { try await database.apply([.title("Gnu page title", url: page)]) }
        try await expectMarks("sync_visit_ad", [.historyPage], database) { try await database.deleteHistory(for: gonePage) }

        // Profiles and open tabs, through the tab session writer.
        let tab = Fixed.id(0xA1), window = Fixed.id(0xA0)
        var profile = Profile(id: Fixed.id(0xA2), name: "Gnu profile")
        func session(tabTitle: String?, profiles: [Profile]) -> TabSession {
            let tabs = tabTitle.map { [TabEntry(id: tab, url: URL(string: "https://gnu-tab.example/")!, title: $0, createdAt: date, lastActiveAt: date)] } ?? []
            return TabSession(
                windows: [WindowSession(id: window, tabIDs: tabs.map(\.id), panes: [tabs.first?.id], focusedPane: 0)],
                tabs: tabs, recentlyClosed: [], profiles: profiles)
        }
        func write(_ value: TabSession) async {
            database.tabSession.enqueue(.session(value))
            await database.tabSession.flush()
        }
        try await expectMarks("sync_profile_ai, sync_tab_ai", [.profile, .device], database) {
            await write(session(tabTitle: "Gnu tab", profiles: [.personal, profile]))
        }
        profile.name = "Gnu profile renamed"
        try await expectMarks("sync_profile_au, sync_tab_au", [.profile, .device], database) {
            await write(session(tabTitle: "Gnu tab renamed", profiles: [.personal, profile]))
        }
        try await expectMarks("sync_profile_ad, sync_tab_ad", [.profile, .device], database) {
            await write(session(tabTitle: nil, profiles: [.personal]))
        }
        // An archived tab marks nothing, but feeds the archive's index.
        try await emptyOutbox(database)
        database.tabSession.enqueue(.archive([TabEntry(id: Fixed.id(0xA3), url: URL(string: "https://gnu-arch.example/")!, title: "Gnu archived", createdAt: date)], at: date))
        await database.tabSession.flush()
        #expect(try await database.syncOutbox().isEmpty, "an archived tab is not this device's open tab", sourceLocation: sourceLocation)
        await database.historyRecorder.flush()
    }

    /// The rows `writeEveryTrigger` left, found through each search.
    static func expectSearchesFindTheWrites(_ database: AppDatabase, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        #expect(try await database.searchHistory("gnu").map(\.url.absoluteString) == ["https://gnu-page.example/path"], sourceLocation: sourceLocation)
        #expect(try await database.searchHistory("gone").isEmpty, sourceLocation: sourceLocation)
        #expect(try await database.readingList(matching: "gnu").map(\.url.absoluteString) == ["https://gnu-read.example/"], sourceLocation: sourceLocation)
        #expect(try await database.readingList(matching: "gone").isEmpty, sourceLocation: sourceLocation)
        #expect(try await database.searchArchivedTabs("gnu").map(\.entry.title) == ["Gnu archived"], sourceLocation: sourceLocation)
        #expect(try await database.favorites().map(\.title).contains("Gnu favorite"), sourceLocation: sourceLocation)
    }

    /// SQLite's `integrity_check`, then FTS5's for every index present (`FTSIntegrity`).
    static func integrity(_ database: AppDatabase, except skipped: Set<String> = []) async throws -> [String] {
        try await database.writer.write { db in
            #expect(try String.fetchAll(db, sql: "PRAGMA integrity_check") == ["ok"])
            return try FTSIntegrity.check(db, except: skipped)
        }
    }
}
