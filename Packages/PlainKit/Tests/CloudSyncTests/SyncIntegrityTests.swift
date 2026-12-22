import BrowserCore
import CloudKit
@testable import CloudSync
import Foundation
import PlainSQLite
@testable import Storage
import Testing

/// Sync data-loss cases from the pre-submission bug audit (build/bug-audit-proof/findings.md:
/// D2, D4, D5, D8, D9): each fails without its fix.
@Suite struct SyncIntegrityTests {
    let server = FakeServer()

    private func url(_ path: String) -> URL { URL(string: "https://example.com/\(path)")! }

    /// Change times have millisecond resolution and a tie goes by fingerprint, not to the later
    /// edit: the next edit waits for the clock to move on (no fixed sleep).
    private func nextMillisecond() async {
        let start = Date()
        while Date().timeIntervalSince(start) < 0.002 { await Task.yield() }
    }

    private func pair() async throws -> (FakeDevice, FakeDevice) {
        let a = try FakeDevice("A", server: server)
        let b = try FakeDevice("B", server: server)
        await a.start()
        await b.start()
        return (a, b)
    }

    /// D2: a rename undone while the rename's upload is on its way still reaches iCloud.
    @Test func anEditUndoneWhileItsSendIsOnItsWayStillGoes() async throws {
        let (a, b) = try await pair()
        try await a.database.addFavorite(url: url("page"), title: "A")
        await a.sync(server)
        await b.sync(server)
        let id = try #require(try await a.database.favorite(for: url("page"))?.id)
        await nextMillisecond()
        try await a.database.renameFavorite(id: id, title: "B")
        await a.coordinator.pushOutbox(deviceNow: true)
        let flying = await a.transport.takeOff(a.coordinator)
        await nextMillisecond()
        try await a.database.renameFavorite(id: id, title: "A")
        await a.coordinator.pushOutbox(deviceNow: true)
        await a.transport.land(flying, a.coordinator, to: server, as: "A")
        await a.send(to: server)
        await b.fetch(from: server)
        #expect(try await b.database.favorite(for: url("page"))?.title == "A")
        let saved = server.records(ofType: SyncRecordType.favorite).first
        #expect(saved?.encryptedValues["title"] as? String == "A")
        #expect(try await a.database.syncOutbox().isEmpty)
    }

    /// D4: a page's delete whose address can't be read is dropped, not taken for a clear of all.
    @Test func aPageDeleteWithAnUnreadableAddressClearsNothing() async throws {
        let a = try FakeDevice("A", server: server)
        await a.start()
        let now = Date()
        try await a.database.apply([
            .visit(HistoryVisit(url: url("x"), title: "X", visitedAt: now.addingTimeInterval(-60))),
            .visit(HistoryVisit(url: url("y"), title: "Y", visitedAt: now.addingTimeInterval(-30))),
        ])
        let record = CKRecord(
            recordType: SyncRecordType.historyClear,
            recordID: CKRecord.ID(recordName: "clear-bad", zoneID: SyncZone.profile(Profile.defaultID)))
        record["to"] = now as NSDate
        record.encryptedValues["url"] = ""
        #expect(SyncRecordCodec.decode(record) == nil)
        await a.coordinator.fetched(modifications: [record], deletions: [])
        #expect(try await a.database.recentVisits(limit: 10).count == 2)
        // A delete of every page (no address at all) still clears.
        let all = CKRecord(
            recordType: SyncRecordType.historyClear,
            recordID: CKRecord.ID(recordName: "clear-all", zoneID: SyncZone.profile(Profile.defaultID)))
        all["to"] = now as NSDate
        await a.coordinator.fetched(modifications: [all], deletions: [])
        #expect(try await a.database.recentVisits(limit: 10).isEmpty)
    }

    /// D5: history cleared offline, then iCloud turned off and on again for the same account: the
    /// clear still goes, and iCloud's copy of the visits never comes back.
    @Test func aClearNotSentWhenSyncStopsGoesWhenTheAccountComesBack() async throws {
        let a = try FakeDevice("A", server: server)
        await a.start()
        try await a.database.apply([.visit(HistoryVisit(url: url("x"), title: "X", visitedAt: Date().addingTimeInterval(-60)))])
        await a.sync(server)
        #expect(server.records(ofType: SyncRecordType.historyPage).count == 1)
        try await a.database.clearHistory(since: nil)
        await a.coordinator.stop()
        await a.start()
        // The engine's state went with the stop: the next fetch brings everything there is.
        server.register("A", fetchesAll: true)
        await a.fetch(from: server)
        #expect(try await a.database.recentVisits(limit: 10).isEmpty)
        await a.send(to: server)
        #expect(server.records(ofType: SyncRecordType.historyClear).count == 1)
        // Another device that fetches it all clears its copy of the visits too.
        let b = try FakeDevice("B", server: server, fetchesAll: true)
        try await b.database.apply([.visit(HistoryVisit(url: url("x"), title: "X", visitedAt: Date().addingTimeInterval(-60)))])
        await b.start()
        await b.fetch(from: server)
        #expect(try await b.database.recentVisits(limit: 10).isEmpty)
    }

    /// D5: a clear held for one account never reaches another.
    @Test func aHeldClearNeverGoesToAnotherAccount() async throws {
        let a = try FakeDevice("A", server: server)
        await a.start(account: "first")
        try await a.database.apply([.visit(HistoryVisit(url: url("x"), title: "X", visitedAt: Date().addingTimeInterval(-60)))])
        try await a.database.clearHistory(since: nil)
        await a.coordinator.stop()
        await a.start(account: "second")
        await a.send(to: server)
        #expect(server.records(ofType: SyncRecordType.historyClear).isEmpty)
        // Back on the first account, it goes.
        await a.coordinator.stop()
        await a.start(account: "first")
        await a.send(to: server)
        #expect(server.records(ofType: SyncRecordType.historyClear).count == 1)
    }

    /// D8: a note longer than iCloud's copy of it survives a round trip (marked read elsewhere).
    @Test func aLongNoteSurvivesAnEditOnAnotherDevice() async throws {
        let (a, b) = try await pair()
        let note = String(repeating: "note ", count: 300)
        try await a.database.saveForLater(SavedPage(url: url("article"), title: "Article", excerpt: note))
        await a.sync(server)
        await b.sync(server)
        #expect(try await b.database.readingListItem(for: url("article"))?.excerpt?.count == SyncLimits.excerpt)
        await nextMillisecond()
        try await b.database.markReadingListRead(url: url("article"))
        await b.sync(server)
        await a.sync(server)
        let item = try #require(try await a.database.readingListItem(for: url("article")))
        #expect(item.isRead)
        #expect(item.excerpt == note)
        #expect(try await a.database.syncOutbox().isEmpty)
    }

    /// D9: the `plain` zone reset alone keeps the record names of the profile zone, so a favorite
    /// deleted offline is still deleted in iCloud.
    @Test func aResetOfThePlainZoneKeepsAFavoritesPendingDelete() async throws {
        let a = try FakeDevice("A", server: server)
        await a.start()
        try await a.database.addFavorite(url: url("gone"), title: "Gone")
        await a.sync(server)
        #expect(server.records(ofType: SyncRecordType.favorite).count == 1)
        try await a.database.removeFavorite(url: url("gone"))
        await a.coordinator.encryptedDataReset(SyncZone.plain)
        await a.send(to: server)
        #expect(server.records(ofType: SyncRecordType.favorite).isEmpty)
        #expect(try await a.database.syncOutbox().isEmpty)
    }
}
