import Foundation
@testable import PlainShared
import Storage
@testable import SystemSync
import Testing

/// Read Later and Add to Favorites from the Share extension: the record the extension writes in
/// the App Group, and the app's import into the real stores (docs/decisions.md, "Share sheet:
/// Read Later and Add to Favorites").
@Suite struct ShareSavesTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "ShareSaves-\(UUID().uuidString)", directoryHint: .isDirectory)
    private var inbox: ShareSaveInbox { ShareSaveInbox(container: folder) }
    private static let a = URL(string: "https://example.com/articles/the-long-way-home")!
    private static let b = URL(string: "https://swift.org/blog")!
    private static let day: TimeInterval = 86_400

    private func clean() { try? FileManager.default.removeItem(at: folder) }

    @Test func aSaveRoundTripsIntoTheReadingListAndFavorites() async throws {
        defer { clean() }
        let database = try AppDatabase.inMemory()
        let first = Date(timeIntervalSince1970: 1_765_000_000.123)
        try inbox.write(ShareSave(place: .readingList, url: Self.a, title: "  The long way home ", savedAt: first))
        try inbox.write(ShareSave(place: .favorites, url: Self.b, title: "Swift Blog", savedAt: first.addingTimeInterval(1)))
        try inbox.write(ShareSave(place: .favorites, url: Self.a, title: nil, savedAt: first.addingTimeInterval(2)))
        // Written whole: nothing temporary is left beside the records.
        let names = try FileManager.default.contentsOfDirectory(atPath: inbox.directory.path)
        #expect(names.count == 3 && names.allSatisfy { !$0.hasPrefix(".tmp-") && $0.hasSuffix(".json") })
        #expect(inbox.pending().map(\.save.place) == [.readingList, .favorites, .favorites], "oldest first")

        #expect(await ShareSaveImport(inbox: inbox).run(into: database) == 3)
        let item = try #require(try await database.readingListItem(for: Self.a))
        #expect(item.title == "The long way home")
        #expect(abs(item.addedAt.timeIntervalSince(first)) < 0.001, "the list orders by the tap, not the import")
        #expect(!item.isRead)
        // In the order they were shared, after any the person had.
        #expect(try await database.favorites().map(\.url) == [Self.b, Self.a])
        #expect(try await database.favorites().map(\.title) == ["Swift Blog", nil])
        #expect(inbox.count == 0 && inbox.pending().isEmpty)
    }

    @Test func duplicatesAndAReimportChangeNothing() async throws {
        defer { clean() }
        let database = try AppDatabase.inMemory()
        try await database.addFavorite(url: Self.b, title: "Mine")
        let now = Date()
        for offset in 0..<2 {
            try inbox.write(ShareSave(place: .readingList, url: Self.a, title: "A", savedAt: now.addingTimeInterval(Double(offset))))
            try inbox.write(ShareSave(place: .favorites, url: Self.b, title: "Shared", savedAt: now.addingTimeInterval(Double(offset))))
        }
        // A crash after the store took them and before the files went: the same records again.
        let copy = folder.appending(path: "copy", directoryHint: .isDirectory)
        try FileManager.default.copyItem(at: inbox.directory, to: copy)
        let importer = ShareSaveImport(inbox: inbox)
        #expect(await importer.run(into: database) == 4)
        // Read since: a replay must not make it unread or move it.
        let read = try #require(try await database.readingListItem(for: Self.a))
        try await database.setReadingListItemRead(id: try #require(read.id), at: now.addingTimeInterval(10))
        try FileManager.default.removeItem(at: inbox.directory)
        try FileManager.default.moveItem(at: copy, to: inbox.directory)
        #expect(await importer.run(into: database) == 4)

        #expect(try await database.readingList().map(\.url) == [Self.a], "one item, however often it was shared")
        let after = try #require(try await database.readingListItem(for: Self.a))
        #expect(after.isRead && after.addedAt == read.addedAt, "a replay changes nothing")
        let favorites = try await database.favorites()
        #expect(favorites.map(\.url) == [Self.b] && favorites.first?.title == "Mine", "an existing favorite stays as it was")
        #expect(inbox.count == 0)
    }

    @Test func whatCanNeverBeReadIsCleared() throws {
        defer { clean() }
        let fm = FileManager.default
        try fm.createDirectory(at: inbox.directory, withIntermediateDirectories: true)
        let now = Date()
        // A killed extension's half-written file: gone after an hour, never read before.
        let ms = { (date: Date) in UInt64(date.timeIntervalSince1970 * 1000) }
        let stale = inbox.directory.appending(path: ".tmp-\(ms(now.addingTimeInterval(-2 * 3600)))-a")
        let fresh = inbox.directory.appending(path: ".tmp-\(ms(now.addingTimeInterval(-60)))-b")
        let nameless = inbox.directory.appending(path: ".tmp-nameless")
        for file in [stale, fresh, nameless] { try Data("{\"v\":1".utf8).write(to: file) }
        try Data().write(to: inbox.directory.appending(path: "0-empty.json"))
        // Damaged, from a newer build, and not a web page: removed, never imported.
        try Data("not json".utf8).write(to: inbox.directory.appending(path: "1-damaged.json"))
        try Data(#"{"v":2,"place":"favorites","url":"https://a.example","saved_at":1}"#.utf8).write(to: inbox.directory.appending(path: "2-newer.json"))
        try Data(#"{"v":1,"place":"favorites","url":"file:///etc/hosts","saved_at":1}"#.utf8).write(to: inbox.directory.appending(path: "3-file.json"))
        try Data(#"{"v":1,"place":"elsewhere","url":"https://a.example","saved_at":1}"#.utf8).write(to: inbox.directory.appending(path: "4-place.json"))
        try inbox.write(ShareSave(place: .readingList, url: Self.a, title: nil, savedAt: now))

        #expect(inbox.pending(now: now).map(\.save.url) == [Self.a])
        #expect(Set(try fm.contentsOfDirectory(atPath: inbox.directory.path).filter { !$0.hasSuffix(".json") }) == [fresh.lastPathComponent])
        #expect(try fm.contentsOfDirectory(atPath: inbox.directory.path).filter { $0.hasSuffix(".json") }.count == 1)
        // The extension never writes what the stores cannot hold.
        #expect(throws: (any Error).self) {
            try inbox.write(ShareSave(place: .favorites, url: URL(string: "mailto:a@b.c")!, title: nil, savedAt: now))
        }
        // Nor what it could not read back: an address past the limit is refused, not lost later.
        let long = try #require(URL(string: "https://example.com/?q=" + String(repeating: "a", count: ShareSaveInbox.maxURLBytes)))
        #expect(!ShareSaveInbox.canHold(long))
        #expect(throws: (any Error).self) { try inbox.write(ShareSave(place: .readingList, url: long, title: nil, savedAt: now)) }
    }

    /// What shipped builds left for Save for Later (signed out of Messages), which no build read:
    /// the reading list takes it, however old.
    @Test func shippedSaveForLaterRecordsReachTheReadingList() async throws {
        defer { clean() }
        let database = try AppDatabase.inMemory()
        let legacy = try #require(inbox.legacyDirectory)
        let now = Date()
        func record(_ name: String, _ json: String) throws {
            let dir = legacy.appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(json.utf8).write(to: dir.appending(path: "record.json"))
        }
        let ms = { (date: Date) in UInt64(date.timeIntervalSince1970 * 1000) }
        try record("saved-link", #"{"created_at":\#(ms(now.addingTimeInterval(-6 * Self.day))),"title":"A page","url":"https://example.com/a","v":1}"#)
        try record("saved-old", #"{"created_at":\#(ms(now.addingTimeInterval(-9 * Self.day))),"url":"https://example.com/old","v":1}"#)
        try record("saved-note", #"{"created_at":\#(ms(now)),"text":"look at https://swift.org/blog today","v":1}"#)
        try record("saved-words", #"{"created_at":\#(ms(now)),"text":"just words","v":1}"#)
        // Messages' own records are not touched.
        try record("0190a0b0-0000-7000-8000-000000000001", #"{"v":1}"#)

        // Kept again since, from the app: the item stays as it is, and takes the old note.
        let later = try await database.saveForLater(SavedPage(url: URL(string: "https://swift.org/blog")!, title: "Blog"), at: now.addingTimeInterval(60))
        #expect(await ShareSaveImport(inbox: inbox).run(into: database) == 3)
        let list = try await database.readingList()
        let blog = try #require(list.first { $0.url.absoluteString == "https://swift.org/blog" })
        #expect(abs(blog.addedAt.timeIntervalSince(later.addedAt)) < 0.001, "the newer save stays where it is")
        #expect(Set(list.map(\.url.absoluteString)) == ["https://example.com/a", "https://example.com/old", "https://swift.org/blog"])
        #expect(list.first { $0.url.absoluteString == "https://example.com/a" }?.title == "A page")
        // The note around the link is kept whole, as the item's excerpt.
        #expect(list.first { $0.url.absoluteString == "https://swift.org/blog" }?.excerpt == "look at https://swift.org/blog today")
        // Imported: gone. A note with no link has no place in Plain and is never deleted here;
        // Messages' record stays too.
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: legacy.path)) == ["0190a0b0-0000-7000-8000-000000000001", "saved-words"])
    }

    /// Shipped notes for one page, days apart: all stay, oldest first, in any import order and on
    /// a replay; a page's own excerpt is kept with them; a note that only overlaps another's text
    /// is its own note.
    @Test func notesForOnePageAreMergedNeverOverwritten() async throws {
        defer { clean() }
        let legacy = try #require(inbox.legacyDirectory)
        let now = Date()
        let ms = { (date: Date) in UInt64(date.timeIntervalSince1970 * 1000) }
        func record(_ name: String, _ text: String, _ date: Date) throws {
            let dir = legacy.appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let json = #"{"created_at":\#(ms(date)),"text":"\#(text)","v":1}"#
            try Data(json.utf8).write(to: dir.appending(path: "record.json"))
        }
        let blog = try #require(URL(string: "https://swift.org/blog"))
        let (a, b, c) = ("not useful https://swift.org/blog", "useful https://swift.org/blog", "third https://swift.org/blog")
        let day = { (n: Double) in now.addingTimeInterval((n - 3) * Self.day) }

        // Two in one import: the later after the earlier, though one's text holds the other's.
        let database = try AppDatabase.inMemory()
        try record("saved-1", a, day(1))
        try record("saved-2", b, day(2))
        #expect(await ShareSaveImport(inbox: inbox).run(into: database) == 2)
        #expect(try await database.readingListItem(for: blog)?.excerpt == a + "\n\n" + b)

        // A newer item already there (C, day 3): A and B, a day 1 and 2, go before it, in order.
        let newer = try AppDatabase.inMemory()
        _ = try await newer.keepShared(url: blog, title: nil, notes: [c], at: day(3))
        try record("saved-1", a, day(1))
        try record("saved-2", b, day(2))
        #expect(await ShareSaveImport(inbox: inbox).run(into: newer) == 2)
        #expect(try await newer.readingListItem(for: blog)?.excerpt == [a, b, c].joined(separator: "\n\n"))

        // Stored one at a time, newest first, then replayed: the same text, nothing twice.
        let other = try AppDatabase.inMemory()
        _ = try await other.keepShared(url: blog, title: nil, notes: [b], at: day(2))
        _ = try await other.keepShared(url: blog, title: nil, notes: [a], at: day(1))
        _ = try await other.keepShared(url: blog, title: nil, notes: [b], at: day(2))
        _ = try await other.keepShared(url: blog, title: nil, notes: [a, b], at: day(2))
        #expect(try await other.readingListItem(for: blog)?.excerpt == a + "\n\n" + b)

        // An older item kept in the app keeps its own excerpt, with the newer note after it.
        let kept = try AppDatabase.inMemory()
        _ = try await kept.saveForLater(SavedPage(url: blog, title: "Blog", excerpt: "The page's own words."), at: day(0))
        _ = try await kept.keepShared(url: blog, title: nil, notes: [b], at: day(2))
        #expect(try await kept.readingListItem(for: blog)?.excerpt == "The page's own words.\n\n" + b)
    }

    /// A record goes only once the database has it on disk for good: the first pass stores it
    /// and keeps the file while that cannot be confirmed; later passes only retry the delete, so
    /// a page removed meanwhile never comes back; a relaunch replays it without a duplicate.
    @Test func aRecordStaysUntilTheSaveIsOnDiskForGood() async throws {
        defer { clean() }
        let database = try AppDatabase.inMemory()
        final class Barrier: @unchecked Sendable {
            private let lock = NSLock()
            private var holds = false
            private(set) var asked = 0
            var passes: Bool {
                get { lock.withLock { holds } }
                set { lock.withLock { holds = newValue } }
            }
            func ask() -> Bool { lock.withLock { asked += 1; return holds } }
        }
        let barrier = Barrier()
        let importer = ShareSaveImport(inbox: inbox, durable: { _ in barrier.ask() })
        let saved = Date()
        try inbox.write(ShareSave(place: .readingList, url: Self.a, title: "A", savedAt: saved))
        try inbox.write(ShareSave(place: .favorites, url: Self.b, title: "B", savedAt: saved.addingTimeInterval(1)))

        // Stored, but not known to be on disk for good: both files stay.
        #expect(await importer.run(into: database) == 2)
        #expect(try await database.readingListItem(for: Self.a) != nil)
        #expect(inbox.count == 2 && barrier.asked == 1)

        // Removed in the app meanwhile; the next pass stores nothing again, it only retries.
        try await database.removeFromReadingList(url: Self.a)
        #expect(await importer.run(into: database) == 0)
        #expect(try await database.readingListItem(for: Self.a) == nil, "a removed page never comes back")
        #expect(inbox.count == 2 && barrier.asked == 2)

        // Confirmed: the files go, and nothing changes in the stores.
        barrier.passes = true
        #expect(await importer.run(into: database) == 0)
        #expect(inbox.count == 0)
        #expect(try await database.readingListItem(for: Self.a) == nil)
        #expect(try await database.favorites().map(\.url) == [Self.b])
        // Nothing waiting: no barrier to pay.
        #expect(await importer.run(into: database) == 0)
        #expect(barrier.asked == 3)

        // A power cut before the delete: the next launch replays the file, without a duplicate.
        try inbox.write(ShareSave(place: .readingList, url: Self.b, title: "B", savedAt: saved))
        let first = ShareSaveImport(inbox: inbox, durable: { _ in false })
        #expect(await first.run(into: database) == 1)
        let relaunch = ShareSaveImport(inbox: inbox)
        #expect(await relaunch.run(into: database) == 1)
        #expect(inbox.count == 0)
        #expect(try await database.readingList().filter { $0.url == Self.b }.count == 1)
    }

    /// The writes are ordinary ones: with iCloud sync on, each goes to the outbox to be sent.
    @Test func importedSavesSyncAsAnyOtherChange() async throws {
        defer { clean() }
        let database = try AppDatabase.inMemory()
        _ = try await database.startSyncTracking(markingExisting: false)
        try inbox.write(ShareSave(place: .readingList, url: Self.a, title: nil, savedAt: Date()))
        try inbox.write(ShareSave(place: .favorites, url: Self.b, title: nil, savedAt: Date()))
        #expect(await ShareSaveImport(inbox: inbox).run(into: database) == 2)
        let outbox = Set(try await database.syncOutbox().map(\.entity))
        #expect(outbox.contains(SyncEntity(.readingItem, Self.a.absoluteString)))
        #expect(outbox.contains(SyncEntity(.favorite, Self.b.absoluteString)))
    }

    /// Plain running: a save written after an import (or during one) is picked up by the next,
    /// which the extension's Darwin notification starts; overlapping imports store each once.
    @Test func aSaveWrittenWhileTheAppRunsIsImported() async throws {
        defer { clean() }
        let database = try AppDatabase.inMemory()
        let importer = ShareSaveImport(inbox: inbox)
        #expect(await importer.run(into: database) == 0)

        // The extension's "look again" reaches a process listening for it.
        let name = "dev.plain.tests.share-saves.\(UUID().uuidString)"
        let heard = Heard()
        let observer = Unmanaged.passUnretained(heard).toOpaque()
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), observer,
            { _, observer, _, _, _ in observer.map { Unmanaged<Heard>.fromOpaque($0).takeUnretainedValue().hear() } },
            name as CFString, nil, .deliverImmediately
        )
        defer { CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(), observer) }
        try inbox.write(ShareSave(place: .favorites, url: Self.a, title: nil, savedAt: Date()))
        ShareSaveInbox.notifyApp(name)
        let deadline = Date().addingTimeInterval(5)
        while !heard.value, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(heard.value)
        #expect(await importer.run(into: database) == 1)

        // Several notifications at once: overlapping imports, each save stored once.
        for index in 0..<20 {
            try inbox.write(ShareSave(place: .readingList, url: URL(string: "https://example.com/\(index)")!, title: nil, savedAt: Date()))
        }
        async let one = importer.run(into: database)
        async let two = importer.run(into: database)
        async let three = importer.run(into: database)
        let total = await one + two + three
        #expect(total == 20)
        #expect(try await database.readingList().count == 20 && inbox.count == 0)
    }

    @Test func aNoteGivesItsFirstWebLink() {
        #expect(ShareSaveInbox.firstLink(in: "mail me@a.b or see example.com/x and https://swift.org") != nil)
        #expect(ShareSaveInbox.firstLink(in: "nothing here") == nil)
        #expect(ShareSaveInbox.firstLink(in: "call tel:123") == nil)
    }
}

private final class Heard: @unchecked Sendable {
    private let lock = NSLock()
    private var heard = false
    var value: Bool { lock.withLock { heard } }
    func hear() { lock.withLock { heard = true } }
}
