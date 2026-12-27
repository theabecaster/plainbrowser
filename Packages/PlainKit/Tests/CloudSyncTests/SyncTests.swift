import BrowserCore
import CloudKit
@testable import CloudSync
import Foundation
import PlainSQLite
@testable import Storage
import Testing

@Suite struct SyncTests {
    let server = FakeServer()

    private func url(_ path: String) -> URL { URL(string: "https://example.com/\(path)")! }

    private func pair() async throws -> (FakeDevice, FakeDevice) {
        let a = try FakeDevice("A", server: server)
        let b = try FakeDevice("B", server: server)
        await a.start()
        await b.start()
        return (a, b)
    }

    // MARK: Favorites

    @Test func aFavoriteAddedRenamedAndRemovedOnOneDeviceDoesTheSameOnTheOther() async throws {
        let (a, b) = try await pair()
        try await a.database.addFavorite(url: url("one"), title: "One")
        try await a.database.addFavorite(url: url("two"), title: "Two")
        await a.sync(server)
        await b.sync(server)
        #expect(try await b.database.favorites().map(\.title) == ["One", "Two"])

        let one = try await a.database.favorite(for: url("one"))!
        try await a.database.renameFavorite(id: one.id!, title: "Uno")
        try await a.database.moveFavorite(id: one.id!, to: 1)
        await a.sync(server)
        await b.sync(server)
        #expect(try await b.database.favorites().map(\.title) == ["Two", "Uno"])

        try await a.database.removeFavorite(url: url("two"))
        await a.sync(server)
        await b.sync(server)
        #expect(try await b.database.favorites().map(\.title) == ["Uno"])
        // Nothing B applied goes back as its own change.
        #expect(try await b.database.syncOutbox().isEmpty)
    }

    @Test func theSamePageSavedOnTwoDevicesBecomesOneRecord() async throws {
        let (a, b) = try await pair()
        try await a.database.addFavorite(url: url("same"), title: "Same")
        try await b.database.addFavorite(url: url("same"), title: "Same")
        try await b.database.addFavorite(url: url("b-only"), title: "B")
        for _ in 0..<3 {
            await a.sync(server)
            await b.sync(server)
        }
        #expect(server.records(ofType: SyncRecordType.favorite).count == 2)
        #expect(try await a.database.favorites().map(\.url).sorted { $0.absoluteString < $1.absoluteString }
            == [url("b-only"), url("same")])
        #expect(try await b.database.favorites().count == 2)
    }

    @Test func existingDataMergesAndAnEditElsewhereWinsOverIt() async throws {
        let a = try FakeDevice("A", server: server)
        let b = try FakeDevice("B", server: server)
        // Both had data before sync (an update): A's favorite title is old, B renames it after.
        try await a.database.addFavorite(url: url("page"), title: "Old")
        await a.start()
        await a.sync(server)
        await b.start()
        await b.fetch(from: server)
        let favorite = try await b.database.favorite(for: url("page"))!
        try await b.database.renameFavorite(id: favorite.id!, title: "New")
        await b.sync(server)
        await a.sync(server)
        #expect(try await a.database.favorite(for: url("page"))?.title == "New")
    }

    @Test func anOrderThatArrivesBeforeItsFavoritesStillPlacesThem() async throws {
        let (a, b) = try await pair()
        for name in ["one", "two", "three"] { try await a.database.addFavorite(url: url(name), title: name) }
        let three = try await a.database.favorite(for: url("three"))!
        try await a.database.moveFavorite(id: three.id!, to: 0)
        await a.send(to: server)
        // The order first, then each favorite on its own.
        let unseen = server.takeUnseen("B")
        let order = unseen.modified.filter { $0.recordType == SyncRecordType.favoritesOrder }
        await b.coordinator.fetched(modifications: order, deletions: [])
        for record in unseen.modified where record.recordType == SyncRecordType.favorite {
            await b.coordinator.fetched(modifications: [record], deletions: [])
        }
        #expect(try await b.database.favorites().map(\.title) == ["three", "one", "two"])
    }

    @Test func aBatchOfFavoritesOrderAndDeletionsSyncsCleanly() async throws {
        let (a, b) = try await pair()
        for index in 0..<15 {
            try await a.database.addFavorite(url: url("item-\(index)"), title: "Item \(index)")
        }
        let last = try #require(try await a.database.favorite(for: url("item-14")))
        try await a.database.moveFavorite(id: last.id!, to: 0)
        await a.sync(server)
        await b.sync(server)
        let expected = try await a.database.favorites().map(\.url)
        #expect(try await b.database.favorites().map(\.url) == expected)
        #expect(try await b.database.favorites().map(\.position) == Array(0..<15))
        #expect(try await a.database.syncOutbox().isEmpty)
        #expect(try await b.database.syncOutbox().isEmpty)

        for index in 0..<5 {
            try await a.database.removeFavorite(url: url("item-\(index)"))
        }
        await a.sync(server)
        await b.sync(server)
        let remaining = try await b.database.favorites()
        #expect(remaining.map(\.url) == (try await a.database.favorites().map(\.url)))
        #expect(remaining.map(\.position) == Array(0..<10))
        #expect(try await b.database.syncOutbox().isEmpty)
    }

    @Test func anotherAccountNeverReceivesWhatWasHereBefore() async throws {
        let a = try FakeDevice("A", server: server)
        try await a.database.addFavorite(url: url("old"), title: "Old")
        try await a.database.insertTestTab(url: url("old-tab"), title: "Old tab")
        try await a.database.apply([.visit(HistoryVisit(url: url("page"), title: "P", visitedAt: Date().addingTimeInterval(-60)))])
        await a.start(account: "first")
        await a.coordinator.stop()
        await a.start(account: "second")
        try await a.database.addFavorite(url: url("new"), title: "New")
        try await a.database.apply([.visit(HistoryVisit(url: url("page"), title: "P", visitedAt: Date()))])
        await a.send(to: server)
        let order = try #require(server.records(ofType: SyncRecordType.favoritesOrder).first)
        #expect(order.encryptedValues["urls"] as? [String] == [url("new").absoluteString])
        #expect(server.records(ofType: SyncRecordType.favorite).count == 1)
        let page = try #require(server.records(ofType: SyncRecordType.historyPage).first)
        let visits = try JSONDecoder().decode([SyncedVisit].self, from: page.encryptedValues["visits"] as! Data)
        #expect(visits.count == 1)
    }

    @Test func aPageTheNewAccountHasAlreadySyncsAgainAndIsNeverDeletedThere() async throws {
        let a = try FakeDevice("A", server: server)
        let b = try FakeDevice("B", server: server)
        try await a.database.addFavorite(url: url("shared"), title: "Mine")
        await a.start(account: "first")
        await a.coordinator.stop()
        await a.start(account: "second")
        try await b.database.addFavorite(url: url("shared"), title: "Theirs")
        await b.start(account: "second")
        await b.sync(server)
        await a.fetch(from: server)
        let favorite = try #require(try await a.database.favorite(for: url("shared")))
        try await a.database.renameFavorite(id: favorite.id!, title: "Renamed")
        await a.sync(server)
        #expect(server.records(ofType: SyncRecordType.favorite).count == 1)
        await b.fetch(from: server)
        #expect(try await b.database.favorite(for: url("shared"))?.title == "Renamed")
    }

    @Test func aProfileDatabaseThatOpensLateNeverSendsTheLastAccountsDataAcrossARelaunch() async throws {
        let a = try FakeDevice("A", server: server)
        let work = UUID()
        a.host.addProfile(work)
        let workDatabase = try #require(await a.host.database(for: work))
        try await workDatabase.addFavorite(url: url("work-old"), title: "Old")
        await a.start(account: "first")
        await a.coordinator.stop()
        // The switch: Work's database doesn't open this launch.
        a.host.setUnavailable(work, true)
        await a.start(account: "second")
        await a.send(to: server)
        // Relaunch, Work opens now.
        a.host.setUnavailable(work, false)
        let relaunched = SyncCoordinator(main: a.database, host: a.host, device: SyncDeviceInfo(name: "A", kind: .phone))
        let transport = FakeTransport()
        await relaunched.attach(transport)
        await relaunched.start(account: "second")
        try await workDatabase.addFavorite(url: url("work-new"), title: "New")
        await relaunched.pushOutbox(deviceNow: true)
        await transport.send(relaunched, to: server, as: "A")
        let favorites = server.records(ofType: SyncRecordType.favorite).compactMap { $0.encryptedValues["url"] as? String }
        #expect(favorites == [url("work-new").absoluteString])
    }

    @Test func whatALateDatabaseKeptForTheLastAccountNeverReachesTheNewOne() async throws {
        let a = try FakeDevice("A", server: server)
        let work = UUID()
        a.host.addProfile(work)
        let workDatabase = try #require(await a.host.database(for: work))
        try await workDatabase.apply([.visit(HistoryVisit(url: url("secret"), title: "Secret", visitedAt: Date().addingTimeInterval(-60)))])
        await a.start(account: "first")
        // Work can't open while the account signs out: its tracking and outbox stay as they were.
        a.host.setUnavailable(work, true)
        await a.coordinator.stop()
        a.host.setUnavailable(work, false)
        try await workDatabase.clearHistory(since: nil) // a delete queued for the first account
        await a.start(account: "second")
        await a.send(to: server)
        #expect(server.records(ofType: SyncRecordType.historyClear).isEmpty)
        #expect(server.records(ofType: SyncRecordType.historyPage).isEmpty)
    }

    @Test func aChangeForADatabaseNotStartedForThisAccountIsFetchedAgainNotApplied() async throws {
        let a = try FakeDevice("A", server: server)
        let b = try FakeDevice("B", server: server)
        let work = UUID()
        a.host.addProfile(work)
        b.host.addProfile(work)
        let workDatabase = try #require(await a.host.database(for: work))
        try await workDatabase.apply([.visit(HistoryVisit(url: url("kept"), title: "Kept", visitedAt: Date().addingTimeInterval(-60)))])
        await a.start(account: "first")
        await a.coordinator.stop()
        a.host.setUnavailable(work, true)
        await a.start(account: "second")
        await b.start(account: "second")
        let bWork = try #require(await b.host.database(for: work))
        try await bWork.clearHistory(since: nil)
        await b.sync(server)
        await a.fetch(from: server)
        #expect(await a.coordinator.mustRefetch)
        #expect(try await workDatabase.recentVisits(limit: 10).count == 1)
    }

    @Test func aProfileDeletionFromAnAccountThatNeverHadItDeletesNothing() async throws {
        let a = try FakeDevice("A", server: server)
        let work = UUID()
        try await a.database.insertTestProfile(id: work, name: "Work", position: 1)
        a.host.addProfile(work)
        await a.start(account: "first")
        await a.coordinator.stop()
        await a.start(account: "second")
        let id = CKRecord.ID(recordName: work.uuidString, zoneID: SyncZone.plain)
        await a.coordinator.fetched(modifications: [], deletions: [(id, SyncRecordType.profile)])
        #expect(a.host.deleted.isEmpty)
    }

    @Test func theNewAccountsClearNeverTouchesHistoryKeptFromTheLastAccount() async throws {
        let a = try FakeDevice("A", server: server)
        let b = try FakeDevice("B", server: server)
        let old = Date().addingTimeInterval(-3600)
        try await a.database.apply([
            .visit(HistoryVisit(url: url("kept"), title: "Kept", visitedAt: old)),
            .pick(input: "kep", url: url("kept"), at: old),
        ])
        await a.start(account: "first")
        await a.coordinator.stop()
        await a.start(account: "second")
        // B, on the second account, clears all history: its record reaches A.
        await b.start(account: "second")
        try await b.database.clearHistory(since: nil)
        await b.sync(server)
        await a.fetch(from: server)
        #expect(try await a.database.recentVisits(limit: 10).map(\.url) == [url("kept")])
        let picks = try await a.database.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM inputHistory") }
        #expect(picks == 1)
        // A visit made under the new account is cleared by its next clear.
        // (After the switch, before the clear: a clear covers what was made until it.)
        let fresh = Date()
        try await a.database.apply([.visit(HistoryVisit(url: url("new"), title: "New", visitedAt: fresh))])
        try await Task.sleep(for: .milliseconds(10))
        await b.sync(server)
        try await b.database.clearHistory(since: nil)
        await b.sync(server)
        await a.fetch(from: server)
        #expect(try await a.database.recentVisits(limit: 10).map(\.url) == [url("kept")])
    }

    @Test func aRevisitAfterASwitchNeverSendsTheLastAccountsTitle() async throws {
        let a = try FakeDevice("A", server: server)
        try await a.database.apply([.visit(HistoryVisit(url: url("page"), title: "Secret title", visitedAt: Date().addingTimeInterval(-60)))])
        await a.start(account: "first")
        await a.coordinator.stop()
        await a.start(account: "second")
        try await a.database.apply([.visit(HistoryVisit(url: url("page"), title: nil, visitedAt: Date().addingTimeInterval(1)))])
        await a.send(to: server)
        let page = try #require(server.records(ofType: SyncRecordType.historyPage).first)
        #expect(page.encryptedValues["title"] == nil)
    }

    /// A visit dated ahead of the change stays on the device; the page's next visit goes alone.
    @Test func aVisitDatedAheadOfAnAccountChangeStaysOnTheDevice() async throws {
        let a = try FakeDevice("A", server: server)
        let ahead = Date().addingTimeInterval(3600)
        try await a.database.apply([.visit(HistoryVisit(url: url("page"), title: "Kept", visitedAt: ahead))])
        await a.start(account: "first")
        await a.coordinator.stop()
        await a.start(account: "second")
        let visited = Date()
        try await a.database.apply([.visit(HistoryVisit(url: url("page"), title: nil, visitedAt: visited))])
        await a.send(to: server)
        let page = try #require(server.records(ofType: SyncRecordType.historyPage).first)
        let visits = try JSONDecoder().decode([SyncedVisit].self, from: page.encryptedValues["visits"] as! Data)
        #expect(visits.count == 1)
        #expect(visits.allSatisfy { abs($0.date.timeIntervalSince(visited)) < 0.01 })
        #expect(page.encryptedValues["title"] == nil)
        // The account's clear leaves the kept visit here.
        let b = try FakeDevice("B", server: server)
        await b.start(account: "second")
        try await b.database.clearHistory(since: nil)
        await b.sync(server)
        await a.fetch(from: server)
        #expect(try await a.database.recentVisits(limit: 10).map(\.title) == ["Kept"])
    }

    /// The account holds the same page without a note: the note kept here stays here.
    @Test func aNoteKeptAtAnAccountChangeStaysOnTheDevice() async throws {
        let a = try FakeDevice("A", server: server)
        let b = try FakeDevice("B", server: server)
        let item = try await a.database.saveForLater(SavedPage(url: url("shared"), title: "Mine", excerpt: "Kept note"))
        await a.start(account: "first")
        await a.coordinator.stop()
        await a.start(account: "second")
        try await b.database.saveForLater(SavedPage(url: url("shared"), title: "Theirs"))
        await b.start(account: "second")
        await b.sync(server)
        await a.fetch(from: server)
        try await a.database.setReadingListItemRead(id: item.id!, at: Date())
        await a.sync(server)
        let records = server.records(ofType: SyncRecordType.readingItem)
        #expect(records.count == 1)
        #expect(records.allSatisfy { $0.encryptedValues["excerpt"] == nil })
        #expect(try await a.database.readingListItem(for: url("shared"))?.excerpt == "Kept note")
    }

    /// Signs `a` into the first account, then the second, with a visit to `page` an hour old.
    private func afterAccountChange(_ page: URL) async throws -> FakeDevice {
        let a = try FakeDevice("A", server: server)
        try await a.database.apply([.visit(HistoryVisit(url: page, title: "Kept", visitedAt: Date().addingTimeInterval(-3600)))])
        await a.start(account: "first")
        await a.coordinator.stop()
        await a.start(account: "second")
        return a
    }

    private var clearedPages: [String?] {
        server.records(ofType: SyncRecordType.historyClear).map { $0.encryptedValues["url"] as? String }
    }

    /// Deleting a page with only kept visits stays on the device; a range names no address.
    @Test func deletingAKeptPageStaysOnTheDevice() async throws {
        let a = try await afterAccountChange(url("page"))
        try await a.database.deleteHistory(for: url("page"))
        await a.send(to: server)
        #expect(server.records(ofType: SyncRecordType.historyClear).isEmpty)
        // Nor when everything is sent again.
        try await a.database.markEverythingForSync()
        await a.send(to: server)
        #expect(server.records(ofType: SyncRecordType.historyClear).isEmpty)
        #expect(try await a.database.recentVisits(limit: 10).isEmpty)
        try await a.database.clearHistory(since: Date().addingTimeInterval(-7200))
        await a.send(to: server)
        #expect(clearedPages == [nil])
    }

    @Test func deletingAPageVisitedBeforeAndAfterTheChangeReachesTheAccount() async throws {
        let a = try await afterAccountChange(url("page"))
        try await a.database.apply([.visit(HistoryVisit(url: url("page"), title: "New", visitedAt: Date()))])
        // Before its visit was ever sent.
        try await a.database.deleteHistory(for: url("page"))
        await a.send(to: server)
        #expect(clearedPages == [url("page").absoluteString])
    }

    /// A page fetched from the account, with a visit older than the change, also once its record
    /// is gone from iCloud (past the sync window).
    @Test(arguments: [false, true]) func deletingAFetchedPageReachesTheAccount(recordGone: Bool) async throws {
        let a = try await afterAccountChange(url("other"))
        let b = try FakeDevice("B", server: server)
        await b.start(account: "second")
        try await b.database.apply([.visit(HistoryVisit(url: url("page"), title: "Theirs", visitedAt: Date().addingTimeInterval(-7200)))])
        await b.sync(server)
        await a.fetch(from: server)
        #expect(try await a.database.recentVisits(limit: 10).count == 2)
        if recordGone {
            let record = try #require(server.records(ofType: SyncRecordType.historyPage).first)
            try await a.database.applySyncDeletion(recordName: record.recordID.recordName)
        }
        try await a.database.deleteHistory(for: url("page"))
        await a.send(to: server)
        #expect(clearedPages == [url("page").absoluteString])
        await b.fetch(from: server)
        #expect(try await b.database.recentVisits(limit: 10).isEmpty)
    }

    /// Deleted while nothing goes out, before the account's copy of the page was fetched, also
    /// with a sign-out between: it goes once the account proves to hold the page.
    @Test(arguments: [false, true]) func aDeleteMadeBeforeTheFetchReachesTheAccount(signsOut: Bool) async throws {
        let b = try FakeDevice("B", server: server)
        await b.start(account: "second")
        try await b.database.apply([.visit(HistoryVisit(url: url("page"), title: "Theirs", visitedAt: Date().addingTimeInterval(-7200)))])
        await b.sync(server)
        let a = try await afterAccountChange(url("page"))
        try await a.database.deleteHistory(for: url("page"))
        if signsOut {
            await a.coordinator.stop()
            await a.start(account: "second")
        }
        await a.send(to: server)
        #expect(clearedPages.isEmpty)
        server.register("A", fetchesAll: true)
        await a.fetch(from: server)
        #expect(try await a.database.recentVisits(limit: 10).isEmpty)
        await a.send(to: server)
        #expect(clearedPages == [url("page").absoluteString])
        await b.fetch(from: server)
        #expect(try await b.database.recentVisits(limit: 10).isEmpty)
    }

    /// A delete held while signed out, of a page visited after the change, goes on the return.
    @Test func aHeldDeleteOfAPageTheAccountHoldsGoesOnTheReturn() async throws {
        let a = try await afterAccountChange(url("page"))
        try await a.database.apply([.visit(HistoryVisit(url: url("page"), title: "New", visitedAt: Date()))])
        await a.send(to: server)
        try await a.database.deleteHistory(for: url("page"))
        await a.coordinator.stop()
        await a.start(account: "second")
        await a.send(to: server)
        #expect(clearedPages == [url("page").absoluteString])
    }

    /// Back on an earlier account: a page visited under it reaches it when deleted, also when its
    /// record is past the sync window; one visited under another account, or signed out, stays.
    @Test func deletesAfterAReturnGoToTheAccountThePageWasVisitedUnder() async throws {
        let a = try FakeDevice("A", server: server)
        let old = Date().addingTimeInterval(-40 * 86_400)
        func visit(_ path: String) async throws {
            try await a.database.apply([.visit(HistoryVisit(url: url(path), title: path, visitedAt: old))])
        }
        try await visit("before")
        await a.start(account: "first")
        try await visit("first")
        await a.coordinator.stop()
        try await visit("signed-out")
        await a.start(account: "second")
        try await visit("second")
        await a.coordinator.stop()
        await a.start(account: "first")
        for path in ["before", "first", "signed-out", "second"] { try await a.database.deleteHistory(for: url(path)) }
        await a.send(to: server)
        #expect(Set(clearedPages) == [url("before").absoluteString, url("first").absoluteString])
        #expect(try await a.database.recentVisits(limit: 10).isEmpty)
    }

    /// Deleting other kept things sends nothing to an account that never held them.
    @Test func deletingOtherKeptThingsSendsNothing() async throws {
        let a = try FakeDevice("A", server: server)
        let work = UUID()
        try await a.database.insertTestProfile(id: work, name: "Work", position: 1)
        try await a.database.addFavorite(url: url("kept"), title: "Kept")
        try await a.database.saveForLater(SavedPage(url: url("kept"), title: "Kept"))
        let package = try await a.database.savePackage(key: "1Z999", code: "1Z999", carrier: .ups, name: "Kept")
        await a.start(account: "first")
        await a.coordinator.stop()
        await a.start(account: "second")
        try await a.database.removeFavorite(url: url("kept"))
        try await a.database.removeFromReadingList(url: url("kept"))
        try await a.database.removePackage(id: package.id)
        try await a.database.deleteTestProfile(id: work)
        await a.coordinator.pushOutbox(deviceNow: true)
        #expect(a.transport.pendingDeletes.isEmpty)
        #expect(a.transport.zoneDeletes.isEmpty)
        await a.send(to: server)
        #expect(server.records.allSatisfy { $0.recordType == SyncRecordType.device })
    }

    @Test func aTitleThatLoadsAfterItsVisitReachesTheOtherDevice() async throws {
        let (a, b) = try await pair()
        let visit = HistoryVisit(url: url("late"), title: nil, visitedAt: Date())
        try await a.database.apply([.visit(visit)])
        await a.sync(server)
        await b.sync(server)
        try await a.database.apply([.title("Late Title", url: url("late"), visitedAt: visit.visitedAt)])
        await a.sync(server)
        await b.sync(server)
        #expect(try await b.database.recentVisits(limit: 1).first?.title == "Late Title")
    }

    // MARK: Reading list

    @Test func readStateSyncs() async throws {
        let (a, b) = try await pair()
        try await a.database.saveForLater(SavedPage(url: url("article"), title: "Article"))
        await a.sync(server)
        await b.sync(server)
        let item = try #require(try await b.database.readingListItem(for: url("article")))
        #expect(!item.isRead)
        #expect(!item.hasCopy) // The offline copy stays on the device that saved it.
        // Change times have millisecond resolution, and this whole exchange can take less than
        // one: two edits in the same millisecond tie, and the tie goes by fingerprint, not to the
        // later edit. Real devices are never that close; let the clock move on.
        try await Task.sleep(for: .milliseconds(2))
        try await b.database.markReadingListRead(url: url("article"))
        await b.sync(server)
        await a.sync(server)
        #expect(try await a.database.readingListItem(for: url("article"))?.isRead == true)
        try await a.database.removeFromReadingList(url: url("article"))
        await a.sync(server)
        await b.sync(server)
        #expect(try await b.database.readingList().isEmpty)
    }

    // MARK: History

    @Test func visitsUnionAndADeleteOrClearReachesEveryDevice() async throws {
        let c = try FakeDevice("C", server: server)
        let (a, b) = try await pair()
        let now = Date()
        try await a.database.apply([.visit(HistoryVisit(url: url("x"), title: "X", visitedAt: now.addingTimeInterval(-60)))])
        try await b.database.apply([.visit(HistoryVisit(url: url("x"), title: "X", visitedAt: now.addingTimeInterval(-30)))])
        try await b.database.apply([.visit(HistoryVisit(url: url("y"), title: "Y", visitedAt: now.addingTimeInterval(-10)))])
        for _ in 0..<2 {
            await a.sync(server)
            await b.sync(server)
        }
        #expect(try await a.database.recentVisits(limit: 10).count == 3)
        #expect(try await b.database.recentVisits(limit: 10).count == 3)

        try await a.database.deleteHistory(for: url("x"))
        await a.sync(server)
        await b.sync(server)
        #expect(try await b.database.recentVisits(limit: 10).map(\.url) == [url("y")])

        try await b.database.clearHistory(since: nil)
        await b.sync(server)
        await a.sync(server)
        #expect(try await a.database.recentVisits(limit: 10).isEmpty)
        // A visit another device recorded before the clear, sent late, never comes back.
        try await c.database.apply([.visit(HistoryVisit(url: url("z"), title: "Z", visitedAt: now.addingTimeInterval(-5)))])
        await c.start()
        await c.fetch(from: server)
        #expect(try await c.database.recentVisits(limit: 10).isEmpty)
    }

    @Test func oldVisitsStayOnTheirDevice() async throws {
        let (a, b) = try await pair()
        let old = Date().addingTimeInterval(-FixedChoices.historySyncWindow - 3600)
        try await a.database.apply([.visit(HistoryVisit(url: url("old"), title: "Old", visitedAt: old))])
        await a.sync(server)
        await b.sync(server)
        #expect(try await b.database.recentVisits(limit: 10).isEmpty)
        #expect(server.records(ofType: SyncRecordType.historyPage).isEmpty)
    }

    // MARK: Devices and profiles

    @Test func openTabsGoToOtherDevicesAndPrivateNeverDoes() async throws {
        let (a, b) = try await pair()
        try await a.database.insertTestTab(url: url("open"), title: "Open")
        try await a.database.insertTestTab(url: url("archived"), title: "Archived", archived: true)
        await a.sync(server)
        await b.sync(server)
        let devices = try await b.database.otherDevices()
        #expect(devices.map(\.name) == ["A"])
        #expect(devices.first?.tabs.map(\.url) == [url("open")])
        // A device never lists itself.
        #expect(try await a.database.otherDevices().isEmpty)
        // Every page-naming field is encrypted.
        let record = try #require(server.records(ofType: SyncRecordType.device).first)
        #expect(record["tabs"] == nil && record.encryptedValues["tabs"] != nil)
    }

    @Test func profilesGoThroughTheAppAndADeletedProfileIsDeletedEverywhere() async throws {
        let (a, b) = try await pair()
        let work = UUID()
        try await a.database.insertTestProfile(id: work, name: "Work", position: 1)
        a.host.addProfile(work)
        await a.sync(server)
        await b.sync(server)
        #expect(b.host.applied.map(\.name).contains("Work"))
        try await a.database.deleteTestProfile(id: work)
        await a.sync(server)
        #expect(a.transport.zoneDeletes.isEmpty) // sent
        await b.fetch(from: server)
        #expect(b.host.deleted == [work])
    }

    @Test func newProfileAndItsDataInTheSameFetchBatchAreApplied() async throws {
        let (a, b) = try await pair()
        let c = try FakeDevice("C", server: server)
        await c.start()

        let work = UUID()
        try await a.database.insertTestProfile(id: work, name: "Work", position: 1)
        a.host.addProfile(work)
        let aWork = try #require(await a.host.database(for: work))
        try await aWork.addFavorite(url: url("work-fav"), title: "Work Fav")
        await a.send(to: server)

        // Deliver the profile's data BEFORE its profile record in the same fetch batch.
        let unseenB = server.takeUnseen("B")
        let dataFirst = unseenB.modified.filter { $0.recordType != SyncRecordType.profile }
            + unseenB.modified.filter { $0.recordType == SyncRecordType.profile }
        await b.coordinator.fetched(modifications: dataFirst, deletions: [])
        #expect(b.host.applied.map(\.id).contains(work))
        #expect(!(await b.coordinator.mustRefetch))
        let bWork = try #require(await b.host.database(for: work))
        #expect(try await bWork.favorites().map(\.url) == [url("work-fav")])

        // When the new profile's database fails to open, installing the profile first ensures
        // `unavailable()` recognizes it and sets `mustRefetch` instead of silently skipping.
        c.host.setUnavailable(work, true)
        let unseenC = server.takeUnseen("C")
        await c.coordinator.fetched(modifications: unseenC.modified, deletions: [])
        #expect(c.host.applied.map(\.id).contains(work))
        #expect(await c.coordinator.mustRefetch)
    }

    @Test func anUndecodableOutboxItemDoesNotStallOtherItems() async throws {
        let (a, b) = try await pair()
        try await a.database.saveForLater(SavedPage(url: url("corrupt"), title: "Corrupt"))
        try await a.database.addFavorite(url: url("good"), title: "Good")
        try await a.database.writer.write { db in
            try db.execute(
                sql: "UPDATE readingListItem SET addedAt = 'not-a-date' WHERE url = ?",
                arguments: [url("corrupt").absoluteString])
        }
        await a.sync(server)
        await b.sync(server)
        #expect(try await b.database.favorites().map(\.url) == [url("good")])
        // The undecodable reading-list item stays queued rather than being dropped or stalling favorites.
        let remainingKinds = try await a.database.syncOutbox().map(\.entity.kind)
        #expect(remainingKinds.contains(.readingItem))
    }

    // MARK: Accounts and errors

    @Test func anotherAccountGetsOnlyNewChanges() async throws {
        let a = try FakeDevice("A", server: server)
        try await a.database.addFavorite(url: url("mine"), title: "Mine")
        await a.start(account: "first")
        await a.coordinator.stop()
        await a.start(account: "second")
        // Nothing of the first account's data; only this device's own entry, which a start sends
        // to an account it never reached (`refreshDeviceIfDue`).
        #expect(try await a.database.syncOutbox().map(\.entity) == [SyncEntity(.device, "")])
        try await a.database.addFavorite(url: url("new"), title: "New")
        #expect(try await a.database.syncOutbox().map(\.entity.key).contains(url("new").absoluteString))
        // Signing out keeps the data.
        await a.coordinator.stop()
        #expect(try await a.database.favorites().count == 2)
        #expect(!a.database.isSyncTracking)
    }

    @Test func aConflictTakesTheNewerValue() async throws {
        let (a, b) = try await pair()
        try await a.database.addFavorite(url: url("c"), title: "A")
        await a.sync(server)
        await b.sync(server)
        // B's later rename reaches the server first; A's older pending rename hits the conflict.
        let favoriteA = try await a.database.favorite(for: url("c"))!
        try await a.database.renameFavorite(id: favoriteA.id!, title: "A2")
        try await Task.sleep(for: .milliseconds(20))
        let favoriteB = try await b.database.favorite(for: url("c"))!
        try await b.database.renameFavorite(id: favoriteB.id!, title: "B2")
        await b.send(to: server)
        let serverRecord = try #require(server.records(ofType: SyncRecordType.favorite).first)
        await a.coordinator.pushOutbox()
        let mine = try #require(await a.coordinator.record(for: serverRecord.recordID))
        let error = CKError(.serverRecordChanged, userInfo: [CKRecordChangedErrorServerRecordKey: serverRecord])
        await a.coordinator.sent(saved: [], failedSaves: [(mine, error)], deleted: [], failedDeletes: [])
        // B's rename is the newer one: it wins on A too, and A sends nothing more for it.
        #expect(try await a.database.favorite(for: url("c"))?.title == "B2")
        await a.coordinator.pushOutbox()
        #expect(try await a.database.syncOutbox().isEmpty)
        let full = CKError(.quotaExceeded)
        await a.coordinator.sent(saved: [], failedSaves: [(mine, full)], deleted: [], failedDeletes: [])
        #expect(a.host.isFull)
    }

    @Test func recordsRoundTripAndEncryptTheirPages() throws {
        let id = CKRecord.ID(recordName: "r", zoneID: SyncZone.profile(Profile.defaultID))
        let payloads: [SyncPayload] = [
            .favorite(url: url("f"), title: "F"),
            .favoritesOrder([url("a"), url("b")]),
            .readingItem(SyncedReadingItem(url: url("r"), title: "R", siteName: "S", excerpt: "E", addedAt: Date(timeIntervalSince1970: 1), readAt: nil)),
            .historyPage(url: url("h"), title: "H", visits: [SyncedVisit(date: Date(timeIntervalSince1970: 5), kind: .typed)]),
            .package(SyncedPackage(
                key: "1Z999", code: "1Z 999", carrier: .ups, name: "Shoes", savedAt: Date(timeIntervalSince1970: 7),
                receivedAt: Date(timeIntervalSince1970: 9), sourceURL: url("p"), sourceTitle: "Order")),
            .package(SyncedPackage(
                key: "1Z998", code: "1Z998", carrier: .ups, name: "UPS", savedAt: Date(timeIntervalSince1970: 7),
                receivedAt: nil, sourceURL: nil, sourceTitle: nil)),
        ]
        for payload in payloads {
            let record = SyncRecordCodec.record(for: payload, id: id, type: "T", modifiedAt: Date(), systemFields: nil)
            for key in ["url", "title", "urls", "visits", "key", "code", "carrier", "name", "sourceURL", "sourceTitle"] {
                #expect(record[key] == nil)
            }
            let type = switch payload {
            case .favorite: SyncRecordType.favorite
            case .favoritesOrder: SyncRecordType.favoritesOrder
            case .readingItem: SyncRecordType.readingItem
            case .package: SyncRecordType.package
            default: SyncRecordType.historyPage
            }
            let typed = SyncRecordCodec.record(for: payload, id: id, type: type, modifiedAt: Date(), systemFields: nil)
            guard case .payload(let decoded, _)? = SyncRecordCodec.decode(typed) else {
                Issue.record("did not decode \(payload)")
                continue
            }
            #expect(decoded == payload)
        }
    }
}
