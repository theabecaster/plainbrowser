import BrowserCore
import Foundation
import PlainSQLite
@testable import Storage
import Testing

/// iCloud sync's side of the database: tracking, the outbox, record names and system fields,
/// payloads and snapshots, applying records and deletions, history deletes, other devices, and
/// stopping and restarting for another account.
@Suite struct SyncScenarios {
    @Test func sync() async throws {
        let run = try ScenarioRun("Sync")
        run.witnessFrecency([.update, .merge])
        let db = run.database, i = run.inputs
        let now = i.date(Fixed.date(40 * 86_400))
        let fav = i.url("https://fav.example/"), fav2 = i.url("https://fav2.example/x")
        let page = i.url("https://page.example/article"), read = i.url("https://read.example/later")
        let work = Fixed.id(0x200)
        try await db.addFavorite(url: fav, title: i.text("Fav"))
        try await db.apply([
            .visit(HistoryVisit(url: page, title: i.text("Article"), visitedAt: i.date(Fixed.date(39 * 86_400)), kind: .typed)),
            .visit(HistoryVisit(url: i.url("https://stale.example/"), title: nil, visitedAt: i.date(Fixed.date(0)))),
        ])
        try await db.saveForLater(SavedPage(url: read, title: i.text("Later")), at: i.date(Fixed.date(39 * 86_400 + 5)))
        let tab = TabEntry(id: Fixed.id(1), url: i.url("https://tab.example/"), title: i.text("Tab"), createdAt: i.date(Fixed.date(1)))
        let profiles = [Profile(id: Profile.defaultID, name: i.text("Personal")), Profile(id: work, name: i.text("Work"))]
        db.tabSession.enqueue(.session(TabSession(
            windows: [WindowSession(id: Fixed.id(0x100), tabIDs: [tab.id], panes: [tab.id], focusedPane: 0)],
            tabs: [tab], profiles: profiles)))
        await db.tabSession.flush()

        try await run.step("isSyncTracking before") { db.isSyncTracking }
        try await run.step("syncDeviceID() makes one") { try await db.syncDeviceID() }
        try await run.step("syncDeviceID() again") { try await db.syncDeviceID() }
        try await run.step("startSyncTracking(account: acct-1, now)") { try await db.startSyncTracking(account: i.text("acct-1"), now: now) }
        try await run.step("isSyncTracking") { db.isSyncTracking }
        try await run.step("syncOutbox()") { try await db.syncOutbox() }
        try await run.step("syncOutbox(limit: 2)") { try await db.syncOutbox(limit: i.value(2)) }
        try await run.step("syncState(account)") { try await db.syncState(AppDatabase.syncAccountKey) }
        try await run.step("setSyncState(engine)") { try await db.setSyncState(i.text("engine"), i.blob(Data([0, 1, 2, 0]))) }
        try await run.step("syncState(engine)") { try await db.syncState(i.text("engine")) }
        try await run.step("setSyncState(engine, nil)") { try await db.setSyncState(i.text("engine"), nil) }

        let favEntity = SyncEntity(.favorite, fav.absoluteString)
        try await run.step("pendingSyncChange(fav)") { try await db.pendingSyncChange(favEntity) }
        let first = try #require(try await db.pendingSyncChange(favEntity))
        try await run.step("renameFavorite while tracking") {
            try await db.renameFavorite(id: try #require(try await db.favorite(for: fav)?.id), title: i.text("Fav renamed"))
        }
        try await run.step("markSyncSent(fav, stale revision)") { try await db.markSyncSent(favEntity, revision: first.revision) }
        try await run.step("pendingSyncChange(fav) still") { try await db.pendingSyncChange(favEntity) }
        let second = try #require(try await db.pendingSyncChange(favEntity))
        try await run.step("markSyncSent(fav, current revision)") { try await db.markSyncSent(favEntity, revision: second.revision) }
        try await run.step("markForSync(fav, at)") { try await db.markForSync(favEntity, at: i.date(Fixed.date(50))) }
        try await run.step("markForSync(fav) again keeps the first") { try await db.markForSync(favEntity, at: i.date(Fixed.date(60))) }
        try await run.step("markSyncSent(fav, nil)") { try await db.markSyncSent(favEntity, revision: nil) }

        try await run.step("syncRecordName(fav, creating: false)") { try await db.syncRecordName(for: favEntity, creating: false) }
        try await run.step("syncRecordName(fav) random") { try await db.syncRecordName(for: favEntity) }
        try await run.step("syncRecordName(order, proposed)") {
            try await db.syncRecordName(for: SyncEntity(.favoritesOrder, ""), proposed: i.text("rec-order"))
        }
        try await run.step("syncRecordName(page, proposed)") {
            try await db.syncRecordName(for: SyncEntity(.historyPage, page.absoluteString), proposed: i.text("rec-page"))
        }
        try await run.step("syncEntity(forRecordName: rec-order)") { try await db.syncEntity(forRecordName: i.text("rec-order")) }
        try await run.step("syncEntity(forRecordName: missing)") { try await db.syncEntity(forRecordName: i.text("missing")) }
        try await run.step("saveSyncSystemFields(rec-order, hash)") {
            try await db.saveSyncSystemFields(i.blob(Data([0xCA, 0xFE])), recordName: i.text("rec-order"), hash: i.text("h-order"), modifiedAt: i.date(Fixed.date(70)))
        }
        try await run.step("saveSyncSystemFields(rec-page, no hash)") {
            try await db.saveSyncSystemFields(i.blob(Data([0x01])), recordName: i.text("rec-page"))
        }
        try await run.step("syncSystemFields(rec-order)") { try await db.syncSystemFields(recordName: i.text("rec-order")) }
        try await run.step("syncLastHash(rec-order)") { try await db.syncLastHash(recordName: i.text("rec-order")) }

        for (label, entity) in [
            ("favorite", favEntity), ("favoritesOrder", SyncEntity(.favoritesOrder, "")),
            ("readingItem", SyncEntity(.readingItem, read.absoluteString)), ("historyPage", SyncEntity(.historyPage, page.absoluteString)),
            ("historyPage stale", SyncEntity(.historyPage, "https://stale.example/")), ("profile", SyncEntity(.profile, work.uuidString)),
            ("device", SyncEntity(.device, "")), ("favorite gone", SyncEntity(.favorite, "https://gone.example/")),
        ] {
            try await run.step("syncPayload(\(label))") { try await db.syncPayload(for: entity, now: now) }
        }
        try await run.step("syncSnapshot(historyPage)") {
            try await db.syncSnapshot(for: SyncEntity(.historyPage, page.absoluteString), recordName: i.text("rec-page"), now: now)
        }
        try await run.step("syncLocalWins(fav over older)") {
            try await db.syncLocalWins(favEntity, over: .favorite(url: fav, title: i.text("Remote")), modifiedAt: i.date(Fixed.date(1)), now: now)
        }

        try await run.step("applySyncRecord(new favorite)") {
            try await db.applySyncRecord(recordName: i.text("r-fav2"), payload: .favorite(url: fav2, title: i.text("Remote fav")),
                                         modifiedAt: i.date(Fixed.date(80)), systemFields: i.blob(Data([2])), now: now)
        }
        try await run.step("applySyncRecord(fav under another name: merge)") {
            try await db.applySyncRecord(recordName: i.text("a-fav-other"), payload: .favorite(url: fav, title: i.text("Merged")),
                                         modifiedAt: i.date(Fixed.date(90)), systemFields: nil, now: now)
        }
        try await run.step("takeSyncLosers(a-fav-other)") { try await db.takeSyncLosers(winner: i.text("a-fav-other")) }
        try await run.step("applySyncRecord(favoritesOrder)") {
            try await db.applySyncRecord(recordName: i.text("rec-order"), payload: .favoritesOrder([fav2, fav]),
                                         modifiedAt: i.date(Fixed.date(95)), systemFields: nil, now: now)
        }
        try await run.step("applySyncRecord(readingItem)") {
            try await db.applySyncRecord(recordName: i.text("r-read2"), payload: .readingItem(SyncedReadingItem(
                url: i.url("https://read.example/remote"), title: i.text("Remote read"), siteName: nil, excerpt: i.text(""),
                addedAt: i.date(Fixed.date(100)), readAt: i.date(Fixed.date(110)))), modifiedAt: i.date(Fixed.date(110)), systemFields: nil, now: now)
        }
        try await run.step("applySyncRecord(historyPage with visits)") {
            try await db.applySyncRecord(recordName: i.text("rec-page"), payload: .historyPage(url: page, title: i.text("Remote title"), visits: [
                SyncedVisit(date: i.date(Fixed.date(39 * 86_400)), kind: .typed),
                SyncedVisit(date: i.date(Fixed.date(39 * 86_400 + 30.0005)), kind: .link),
            ]), modifiedAt: i.date(Fixed.date(39 * 86_400 + 40)), systemFields: nil, now: now)
        }
        try await run.step("applySyncRecord(profile rename)") {
            try await db.applySyncRecord(recordName: i.text("r-work"), payload: .profile(id: work, name: i.text("Job"), position: i.value(1)),
                                         modifiedAt: i.date(Fixed.date(120)), systemFields: nil, now: now)
        }
        try await run.step("savedProfiles()") { try await db.savedProfiles() }
        try await run.step("applySyncRecord(historyClear of page)") {
            try await db.applySyncRecord(recordName: i.text("r-clear"), payload: .historyClear(SyncedHistoryClear(
                id: i.text("clear-1"), url: page, from: nil, to: i.date(Fixed.date(39 * 86_400 + 10)))),
                modifiedAt: i.date(Fixed.date(39 * 86_400 + 10)), systemFields: nil, now: now)
        }
        try await run.step("recentVisits() after remote clear") { try await db.recentVisits(limit: 10) }
        try await run.step("applySyncDeletion(r-fav2)") { try await db.applySyncDeletion(recordName: i.text("r-fav2")) }
        try await run.step("applySyncDeletion(unknown)") { try await db.applySyncDeletion(recordName: i.text("unknown")) }

        try await run.step("deleteHistory(for: page) while tracking") { try await db.deleteHistory(for: page) }
        try await run.step("clearHistory(since:) while tracking") { try await db.clearHistory(since: i.date(Fixed.date(0))) }
        try await run.step("syncPayload(historyClear of the delete)") {
            let id = try await db.syncOutbox().first { $0.entity.kind == .historyClear }?.entity.key ?? ""
            return try await db.syncPayload(for: SyncEntity(.historyClear, id), now: now)
        }
        try await run.step("expireSyncHistory(now: far)") { try await db.expireSyncHistory(now: i.date(Fixed.date(3 * 365 * 86_400))) }

        let device = OtherDevice(id: i.text("dev-1"), name: i.text("iPad ✦"), kind: .pad, updatedAt: i.date(now), tabs: [
            DeviceTab(url: i.url("https://ipad.example/1"), title: i.text("One"), profileID: Profile.defaultID, lastActiveAt: i.date(Fixed.date(5))),
            DeviceTab(url: i.url("https://ipad.example/2"), title: nil, profileID: work, lastActiveAt: i.date(Fixed.date(6))),
        ])
        try await run.step("saveOtherDevice(dev-1)") { try await db.saveOtherDevice(device) }
        try await run.step("otherDevices(now)") { try await db.otherDevices(now: now) }
        try await run.step("otherDevices(work, now)") { try await db.otherDevices(profile: work, now: now) }
        try await run.step("otherDevices(far future)") { try await db.otherDevices(now: i.date(Fixed.date(4 * 365 * 86_400))) }
        try await run.step("removeOtherDevice(dev-1)") { try await db.removeOtherDevice(id: i.text("dev-1")) }

        try await run.step("forgetSyncRecord(rec-page)") { try await db.forgetSyncRecord(i.text("rec-page")) }
        try await run.step("markEverythingForSync(now)") { try await db.markEverythingForSync(now: now) }
        try await run.step("stopSyncTracking()") { try await db.stopSyncTracking() }
        try await run.step("addFavorite while stopped") { try await db.addFavorite(url: i.url("https://after.example/"), title: nil) }
        try await run.step("startSyncTracking(acct-2, markingExisting: false, resetting: true)") {
            try await db.startSyncTracking(account: i.text("acct-2"), markingExisting: false, resetting: true, now: now)
        }
        try await run.step("syncSnapshot(excluded favorite)") {
            try await db.syncSnapshot(for: SyncEntity(.favorite, "https://after.example/"), recordName: nil, now: now)
        }
        try await run.step("syncState(account) after") { try await db.syncState(AppDatabase.syncAccountKey) }
        try run.finish()
    }

    /// Outbox revisions, asserted by behavior rather than by value (plan, "Scenario transcripts").
    @Test func outboxRevisionsAreFreshAndNeverReused() async throws {
        let db = try AppDatabase.inMemory()
        try await db.startSyncTracking()
        let entity = SyncEntity(.favorite, "https://a.example/")
        try await db.addFavorite(url: URL(string: entity.key)!, title: "A")
        let first = try #require(try await db.pendingSyncChange(entity))
        try await db.markSyncSent(entity, revision: first.revision)
        #expect(try await db.pendingSyncChange(entity) == nil)
        // Re-marked after its row went: a new revision, above every one before.
        try await db.removeFavorite(url: URL(string: entity.key)!)
        let second = try #require(try await db.pendingSyncChange(entity))
        #expect(second.revision > first.revision)
        // A stale acknowledgement leaves the newer change.
        try await db.renameFavorite(id: 999, title: "x")
        try await db.markSyncSent(entity, revision: first.revision)
        #expect(try await db.pendingSyncChange(entity)?.revision == second.revision)
        let all = try await db.syncOutbox().map(\.revision)
        #expect(all == all.sorted() && Set(all).count == all.count)
    }

    /// SQLite-clock and Swift-clock stamps, which the transcripts fold to `<now>`, are in the run's
    /// window and ordered.
    @Test func clockStampsAreInTheWindowAndOrdered() async throws {
        let db = try AppDatabase.inMemory()
        let start = Date().addingTimeInterval(-0.002)
        try await db.startSyncTracking()
        try await db.addFavorite(url: URL(string: "https://a.example/")!, title: nil)
        try await db.deleteHistory(for: URL(string: "https://b.example/")!)
        let end = Date().addingTimeInterval(0.002)
        let changes = try await db.syncOutbox()
        #expect(changes.allSatisfy { $0.changedAt >= start && $0.changedAt <= end })
        #expect(changes.map(\.changedAt) == changes.sorted { $0.revision < $1.revision }.map(\.changedAt).sorted())
    }

    /// What `<now>` folds away in the transcripts, asserted first: each history delete's record
    /// carries the bounds it was given and a `toDate` from the delete's moment; its outbox change
    /// is stamped with that `toDate`; later deletes never end earlier; the visits removed are
    /// exactly those inside the bounds; and the payload sends the stored bounds.
    @Test func historyClearBoundsAndRecordsRelate() async throws {
        let db = try AppDatabase.inMemory()
        try await db.startSyncTracking()
        let page = URL(string: "https://clear.example/page")!, other = URL(string: "https://clear.example/other")!
        _ = try await db.importHistory([
            ImportedPage(url: page, title: "Page", date: Fixed.date(100)),
            ImportedPage(url: page, title: "Page", date: Fixed.date(200)),
            ImportedPage(url: other, title: "Other", date: Fixed.date(300)),
            ImportedPage(url: other, title: "Other", date: Fixed.date(50)),
        ])
        let start = Date().addingTimeInterval(-0.002)
        try await db.clearHistory(since: Fixed.date(150))
        let middle = Date().addingTimeInterval(0.002)
        try await db.deleteHistory(for: other)
        let end = Date().addingTimeInterval(0.002)

        struct Clear: Sendable {
            var id: String, url: String?, from: Date?, to: Date
            /// The stored toDate and the outbox stamp, as stored.
            var toValue: DatabaseValue, stamp: DatabaseValue?
        }
        let (clears, visits) = try await db.writer.read { database -> ([Clear], [(String, Date)]) in
            let stamps = try Row.fetchAll(
                database, sql: "SELECT key, changedAt FROM syncOutbox WHERE kind = ?", arguments: [SyncKind.historyClear.rawValue])
            let clears = try Row.fetchAll(database, sql: "SELECT id, url, fromDate, toDate FROM syncHistoryClear").map { row in
                let id: String = row["id"]
                return Clear(
                    id: id, url: row["url"], from: row["fromDate"], to: row["toDate"], toValue: row["toDate"],
                    stamp: stamps.first { ($0["key"] as String) == id }.map { $0["changedAt"] as DatabaseValue })
            }
            let visits = try Row.fetchAll(database, sql: "SELECT url, visitedAt FROM historyVisit ORDER BY visitedAt").map {
                ($0["url"] as String, $0["visitedAt"] as Date)
            }
            return (clears, visits)
        }
        #expect(clears.count == 2)
        guard let range = clears.first(where: { $0.url == nil }), let single = clears.first(where: { $0.url == other.absoluteString }) else {
            Issue.record("missing clear records: \(clears)")
            return
        }
        #expect(range.from == Fixed.date(150))
        #expect(single.from == nil)
        #expect(range.to >= start && range.to <= middle)
        #expect(single.to >= range.to && single.to <= end)
        // The outbox change of each clear is stamped with the clear's own toDate, as stored.
        #expect(range.stamp == range.toValue)
        #expect(single.stamp == single.toValue)
        // Only the visit before the range's start, of the page the single delete left alone, stays.
        #expect(visits.map(\.0) == [page.absoluteString])
        #expect(visits.map(\.1) == [Fixed.date(100)])
        // The payload sends the stored bounds.
        let payload = try await db.syncPayload(for: SyncEntity(.historyClear, range.id), now: end)
        #expect(payload == .historyClear(SyncedHistoryClear(id: range.id, url: nil, from: Fixed.date(150), to: range.to)))
    }
}
