import BrowserCore
import Foundation
import PlainSQLite
@testable import Storage
import Testing

/// What was on the device at a change of iCloud account stays on the device, whatever its date and
/// whatever happens to it later (docs/decisions.md, "iCloud sync", Accounts).
@Suite struct SyncAccountChangeTests {
    private let page = URL(string: "https://a.example/page")!
    private var historyPage: SyncEntity { SyncEntity(.historyPage, page.absoluteString) }
    private var reading: SyncEntity { SyncEntity(.readingItem, page.absoluteString) }
    private var favorite: SyncEntity { SyncEntity(.favorite, page.absoluteString) }

    private func change(_ database: AppDatabase, at now: Date = Date()) async throws {
        try await database.startSyncTracking(account: "second", markingExisting: false, resetting: true, now: now)
    }

    /// What a send of `entity` would carry, by both ways a send reads it; nil when nothing goes.
    private func sent(_ entity: SyncEntity, _ database: AppDatabase) async throws -> SyncPayload? {
        let single = try await database.syncSnapshot(for: entity, recordName: nil).value
        let change = SyncChange(entity: entity, changedAt: Date(), revision: 1)
        let batched = try #require(try await database.syncOutboxSnapshots(for: [change]).first).value
        func payload(_ value: SyncSnapshot.Value) -> SyncPayload? {
            if case .value(let payload) = value { payload } else { nil }
        }
        #expect(payload(single) == payload(batched))
        return payload(single)
    }

    private func isExcluded(_ entity: SyncEntity, _ database: AppDatabase) async throws -> Bool {
        if case .excluded = try await database.syncSnapshot(for: entity, recordName: nil).value { true } else { false }
    }

    private func insertTab(_ id: UUID, _ url: String, at date: Date, in database: AppDatabase) async throws {
        try await database.writer.write { db in
            try db.execute(
                sql: "INSERT INTO tab (id, url, title, position, lastActiveAt, isArchived, profileID) VALUES (?, ?, 'Tab', 0, ?, 0, ?)",
                arguments: [id.uuidString, url, date, Profile.defaultID.uuidString])
        }
    }

    // MARK: Dates ahead of the change

    /// A visit dated after the change (the clock was ahead when it was made, or is behind at the
    /// change) stays; a visit made after the change goes, without the kept one's title.
    @Test(arguments: [0, -7 * 86_400] as [TimeInterval])
    func aVisitDatedAheadOfTheChangeStays(clock: TimeInterval) async throws {
        let database = try AppDatabase.inMemory()
        try await database.startSyncTracking(account: "first")
        let now = Date()
        let kept = clock == 0 ? now.addingTimeInterval(3600) : now.addingTimeInterval(-60)
        try await database.apply([.visit(HistoryVisit(url: page, title: "Kept", visitedAt: kept))])
        try await change(database, at: now.addingTimeInterval(clock))
        #expect(try await sent(historyPage, database) == nil)

        try await database.apply([.visit(HistoryVisit(url: page, title: nil, visitedAt: now))])
        guard case .historyPage(_, let title, let visits) = try await sent(historyPage, database) else {
            Issue.record("a visit made after the change must sync")
            return
        }
        #expect(title == nil)
        #expect(visits.count == 1)
        #expect(visits.allSatisfy { abs($0.date.timeIntervalSince(now)) < 0.01 })
        // Nothing left the device.
        #expect(try await database.recentVisits(limit: 10).count == 2)
    }

    /// The same for a visit that came from another device of the earlier account.
    @Test func aFetchedVisitDatedAheadOfTheChangeStays() async throws {
        let database = try AppDatabase.inMemory()
        try await database.startSyncTracking(account: "first")
        let now = Date()
        try await database.applySyncRecord(
            recordName: "r1",
            payload: .historyPage(url: page, title: "Kept", visits: [SyncedVisit(date: now.addingTimeInterval(3600), kind: .link)]),
            modifiedAt: now, systemFields: nil)
        try await change(database, at: now)
        #expect(try await sent(historyPage, database) == nil)
    }

    /// An open tab last used "after" the change stays too, until it is used again.
    @Test func aTabDatedAheadOfTheChangeStaysUntilItIsUsed() async throws {
        let database = try AppDatabase.inMemory()
        try await database.startSyncTracking(account: "first")
        let now = Date()
        let id = UUID()
        try await insertTab(id, "https://kept.example/", at: now.addingTimeInterval(3600), in: database)
        try await change(database, at: now)
        try await insertTab(UUID(), "https://new.example/", at: now.addingTimeInterval(1), in: database)
        func urls() async throws -> [String] {
            guard case .device(let tabs) = try await sent(SyncEntity(.device, ""), database) else { return [] }
            return tabs.map(\.url.absoluteString).sorted()
        }
        #expect(try await urls() == ["https://new.example/"])
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE tab SET lastActiveAt = ? WHERE id = ?", arguments: [now.addingTimeInterval(2), id.uuidString])
        }
        #expect(try await urls() == ["https://kept.example/", "https://new.example/"])
    }

    // MARK: Edits after the change

    /// Editing what was here at the change, by the person or by Plain, sends nothing.
    @Test func editsOfKeptItemsStay() async throws {
        let database = try AppDatabase.inMemory()
        let saved = try await database.addFavorite(url: page, title: "Kept")
        let item = try await database.saveForLater(SavedPage(url: page, title: "Kept", excerpt: "Note"))
        let package = try await database.savePackage(key: "1Z999", code: "1Z999", carrier: .ups, name: "Kept")
        try await change(database)
        try await database.renameFavorite(id: saved.id!, title: "Edited")
        try await database.setReadingListItemRead(id: item.id!, at: Date())
        try await database.saveForLater(SavedPage(url: page, title: "Saved again"))
        try await database.renamePackage(id: package.id, name: "Edited")
        try await database.setPackageReceived(id: package.id, at: Date())
        for entity in [favorite, reading, SyncEntity(.package, "1Z999")] {
            #expect(try await isExcluded(entity, database))
        }
        // Everything marked again, as after a lost zone: still kept.
        try await database.markEverythingForSync()
        for entity in [favorite, reading, SyncEntity(.package, "1Z999")] {
            #expect(try await isExcluded(entity, database))
        }
        #expect(try await sent(SyncEntity(.favoritesOrder, ""), database) == nil)
    }

    /// The current account holds the same page without a note: the note kept here stays here when
    /// the page is read later.
    @Test func aKeptNoteStaysWhenTheAccountHoldsTheSamePage() async throws {
        let database = try AppDatabase.inMemory()
        let item = try await database.saveForLater(SavedPage(url: page, title: "Kept", siteName: "Kept site", excerpt: "Kept note"))
        try await change(database)
        try await database.applySyncRecord(
            recordName: "r1",
            payload: .readingItem(SyncedReadingItem(
                url: page, title: "Theirs", siteName: nil, excerpt: nil, addedAt: Date(timeIntervalSince1970: 1_000), readAt: nil)),
            modifiedAt: Date(), systemFields: nil)
        try await database.setReadingListItemRead(id: item.id!, at: Date())
        #expect(try await sent(reading, database) == nil)
        #expect(try await database.readingListItem(for: page)?.excerpt == "Kept note")
    }

    /// The same for a favorite the account holds without a title.
    @Test func aKeptTitleStaysWhenTheAccountHoldsTheSameFavorite() async throws {
        let database = try AppDatabase.inMemory()
        try await database.addFavorite(url: page, title: "Kept")
        try await change(database)
        try await database.applySyncRecord(
            recordName: "r1", payload: .favorite(url: page, title: nil), modifiedAt: Date(), systemFields: nil)
        #expect(try await sent(favorite, database) == nil)
        #expect(try await database.favorite(for: page)?.title == "Kept")
    }

    /// The page is read here before the account's own copy of it is fetched.
    @Test func aKeptItemEditedBeforeTheFetchStays() async throws {
        let database = try AppDatabase.inMemory()
        let item = try await database.saveForLater(SavedPage(url: page, title: "Kept", excerpt: "Kept note"))
        try await change(database)
        try await database.setReadingListItemRead(id: item.id!, at: Date())
        try await database.applySyncRecord(
            recordName: "r1",
            payload: .readingItem(SyncedReadingItem(
                url: page, title: "Theirs", siteName: nil, excerpt: "Their note", addedAt: Date(timeIntervalSince1970: 1_000), readAt: nil)),
            modifiedAt: Date().addingTimeInterval(-3600), systemFields: nil)
        #expect(try await sent(reading, database) == nil)
        #expect(try await database.readingListItem(for: page)?.excerpt == "Kept note")
    }

    /// Once both hold the same thing, it is the account's: edits sync as for anything else.
    @Test func anItemTheAccountHoldsAsItIsHereSyncsItsEdits() async throws {
        let database = try AppDatabase.inMemory()
        let item = try await database.saveForLater(SavedPage(url: page, title: "Kept"))
        let saved = try await database.addFavorite(url: page, title: "Kept")
        try await change(database)
        try await database.applySyncRecords([
            SyncIncomingRecord(
                recordName: "r1",
                payload: .readingItem(SyncedReadingItem(
                    url: page, title: "Theirs", siteName: nil, excerpt: "Their note", addedAt: Date(), readAt: nil)),
                modifiedAt: Date(), systemFields: nil),
            SyncIncomingRecord(recordName: "r2", payload: .favorite(url: page, title: "Theirs"), modifiedAt: Date(), systemFields: nil),
        ])
        try await database.setReadingListItemRead(id: item.id!, at: Date())
        try await database.renameFavorite(id: saved.id!, title: "Edited")
        #expect(try await sent(reading, database) != nil)
        #expect(try await sent(favorite, database) == .favorite(url: page, title: "Edited"))
    }

    /// Edited here to just what the account holds, before its copy is fetched: both are the same.
    @Test func anItemEditedToWhatTheAccountHoldsSyncsItsEdits() async throws {
        let database = try AppDatabase.inMemory()
        let saved = try await database.addFavorite(url: page, title: "Kept")
        try await change(database)
        try await database.renameFavorite(id: saved.id!, title: "Theirs")
        try await database.applySyncRecord(
            recordName: "r1", payload: .favorite(url: page, title: "Theirs"), modifiedAt: Date().addingTimeInterval(-3600),
            systemFields: nil)
        try await database.renameFavorite(id: saved.id!, title: "Edited")
        #expect(try await sent(favorite, database) == .favorite(url: page, title: "Edited"))
    }

    /// The account deletes its copy of a page whose note is kept here: the one here stays.
    @Test func aKeptItemOutlivesTheAccountsCopy() async throws {
        let database = try AppDatabase.inMemory()
        try await database.saveForLater(SavedPage(url: page, title: "Kept", excerpt: "Kept note"))
        try await change(database)
        try await database.applySyncRecord(
            recordName: "r1",
            payload: .readingItem(SyncedReadingItem(
                url: page, title: "Theirs", siteName: nil, excerpt: nil, addedAt: Date(), readAt: nil)),
            modifiedAt: Date(), systemFields: nil)
        try await database.applySyncDeletion(recordName: "r1")
        #expect(try await database.readingListItem(for: page)?.excerpt == "Kept note")
    }

    /// A page whose only visits are kept ones is left alone in iCloud: neither sent nor deleted.
    @Test func aPageWithOnlyKeptVisitsIsNotDeletedFromTheAccount() async throws {
        let database = try AppDatabase.inMemory()
        let now = Date()
        let ahead = now.addingTimeInterval(3600)
        try await database.apply([.visit(HistoryVisit(url: page, title: "Kept", visitedAt: ahead))])
        try await change(database, at: now)
        try await database.applySyncRecord(
            recordName: "r1", payload: .historyPage(url: page, title: nil, visits: [SyncedVisit(date: ahead, kind: .link)]),
            modifiedAt: now, systemFields: nil)
        #expect(try await isExcluded(historyPage, database))
        let change = SyncChange(entity: historyPage, changedAt: now, revision: 1)
        let batched = try #require(try await database.syncOutboxSnapshots(for: [change]).first)
        guard case .excluded = batched.value else { Issue.record("left alone"); return }
        // Cleared here, the page is gone and its record goes too.
        try await database.deleteHistory(for: page)
        guard case .gone = try await database.syncSnapshot(for: historyPage, recordName: "r1").value else {
            Issue.record("a page deleted here is deleted there")
            return
        }
    }

    /// A favorite the account holds too keeps its place in the account's order; one it does not
    /// hold is never named there.
    @Test func theOrderNamesOnlyFavoritesTheAccountHolds() async throws {
        let database = try AppDatabase.inMemory()
        let other = URL(string: "https://b.example/")!
        try await database.addFavorite(url: other, title: "Only here")
        try await database.addFavorite(url: page, title: "Kept")
        try await change(database)
        let order = SyncEntity(.favoritesOrder, "")
        #expect(try await sent(order, database) == nil)
        try await database.applySyncRecord(
            recordName: "r1", payload: .favorite(url: page, title: nil), modifiedAt: Date(), systemFields: nil)
        #expect(try await isExcluded(favorite, database))
        #expect(try await sent(order, database) == .favoritesOrder([page]))
    }
}
