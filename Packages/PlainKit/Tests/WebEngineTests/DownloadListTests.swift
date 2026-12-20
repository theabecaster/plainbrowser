#if canImport(UIKit)
import Foundation
import Storage
import Testing
import UIKit
@testable import WebEngine

/// The Downloads list: files land in the folder only once finished (staging outside Files),
/// finished regular downloads are kept across launches while their file exists, private ones are
/// never kept and leave with the private session, Clear List keeps the files, Delete File removes
/// them, a failure leaves no file, and Retry downloads again.
@MainActor
@Suite(.serialized) struct DownloadListTests {
    /// A store in memory standing in for the database.
    final class MemoryStore: DownloadListStore, @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [UUID: DownloadEntry] = [:]
        /// A save that takes this long, as a database still opening does.
        var saveDelay: Duration = .zero

        private var _saves = 0
        var all: [DownloadEntry] { lock.withLock { Array(rows.values) } }
        /// Saves that have run to the end.
        var saves: Int { lock.withLock { _saves } }

        /// Reads that fail before the list reads again, as a database that cannot read for a moment.
        /// Set and read under the store's lock: a retry's read can run while the test heals it.
        private var _failingReads = 0
        var failingReads: Int {
            get { lock.withLock { _failingReads } }
            set { lock.withLock { _failingReads = newValue } }
        }
        struct ReadFailed: Error {}

        /// Reads asked of the store, failed or not.
        private var _reads = 0
        var reads: Int { lock.withLock { _reads } }

        func entries() async throws -> [DownloadEntry] {
            try lock.withLock {
                _reads += 1
                if _failingReads > 0 {
                    _failingReads -= 1
                    throw ReadFailed()
                }
                return rows.values.sorted { $0.finishedAt < $1.finishedAt }
            }
        }
        func save(_ entry: DownloadEntry) async {
            if saveDelay > .zero { try? await Task.sleep(for: saveDelay) }
            lock.withLock {
                rows[entry.id] = entry
                _saves += 1
            }
        }
        func remove(_ ids: [UUID]) async { lock.withLock { for id in ids { rows[id] = nil } } }
        /// A clear whose delete fails (the real store logs it and goes on), as a database that
        /// cannot write for a moment.
        var failsRemoveAll = false
        func removeAll() async { lock.withLock { if !failsRemoveAll { rows = [:] } } }
    }

    /// `/flaky.zip` stops half way the first time it is asked for (its connection closes before
    /// its declared length), then answers in full.
    final class Flaky: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func next() -> Int { lock.withLock { count += 1; return count } }
    }

    static func route(flaky: Flaky) -> @Sendable (TestServer.Request) -> TestServer.Response {
        { request in
            switch request.path {
            case "/notes.txt":
                return .data(Data("notes".utf8), type: "text/plain", headers: ["Content-Disposition": "attachment; filename=\"notes.txt\""])
            case "/archive.zip":
                return .data(Data(count: 4096), type: "application/zip")
            case "/flaky.zip":
                if flaky.next() == 1 {
                    // A declared length the body never reaches: the connection closes short.
                    return .data(Data(count: 1000), type: "application/zip", headers: ["X-Declared-Length": "500000"])
                }
                return .data(Data(count: 1000), type: "application/zip")
            default:
                return Pages.route(request)
            }
        }
    }

    private func download(_ path: String, in harness: Harness, tab: Tab, count: Int) async throws -> Download {
        tab.load(harness.server.url(path))
        try await waitUntil("download \(path)") { harness.host.endedDownloads.count >= count }
        return harness.host.endedDownloads[count - 1]
    }

    @Test func finishedFileMovesIntoTheFolderAndIsKept() async throws {
        let store = MemoryStore()
        let harness = try await Harness(downloadStore: store, route: Self.route(flaky: Flaky()))
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/a")
        let item = try await download("/notes.txt", in: harness, tab: tab, count: 1)
        let file = try #require(item.fileURL)
        #expect(file.deletingLastPathComponent().standardizedFileURL == harness.pool.downloads.directory.standardizedFileURL)
        #expect(try String(contentsOf: file, encoding: .utf8) == "notes")
        // The staging folder is left empty.
        let staging = (try? FileManager.default.contentsOfDirectory(atPath: harness.directory.appending(path: "Partial").path)) ?? []
        #expect(staging.isEmpty)
        try await waitUntil("kept") { store.all.count == 1 }
        #expect(store.all.first?.fileName == "notes.txt")
        #expect(store.all.first?.bytes == 5)
    }

    @Test func keptListComesBackWhileItsFileExists() async throws {
        let store = MemoryStore()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-dl-\(UUID().uuidString)")
        let folder = directory.appending(path: "Downloads")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: folder.appending(path: "kept.txt"))
        let keptID = UUID(), goneID = UUID()
        await store.save(DownloadEntry(id: keptID, fileName: "kept.txt", sourceURL: nil, bytes: 4, finishedAt: Date()))
        await store.save(DownloadEntry(id: goneID, fileName: "gone.txt", sourceURL: nil, bytes: 4, finishedAt: Date()))
        // A partial file an earlier launch left.
        let leftover = directory.appending(path: "Partial/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)

        let harness = try await Harness(downloadStore: store, directory: directory)
        defer { harness.cleanUp() }
        let coordinator = harness.pool.downloads
        await coordinator.load()
        #expect(coordinator.downloads.map(\.id) == [keptID])
        #expect(coordinator.downloads.first?.fileURL?.lastPathComponent == "kept.txt")
        // The load drops the row in a queued write it does not wait for: wait for the write.
        try await waitUntil("a row whose file is gone is dropped") { store.all.map(\.id) == [keptID] }
        #expect(!FileManager.default.fileExists(atPath: leftover.path), "leftover partial files go")

        // Deleted in Files: the list drops it when it opens.
        try FileManager.default.removeItem(at: folder.appending(path: "kept.txt"))
        await coordinator.refreshFiles()
        #expect(coordinator.downloads.isEmpty)
        try await waitUntil("forgotten") { store.all.isEmpty }
    }

    /// A list read that fails leaves the list unread, not empty, and the kept downloads come back
    /// when it goes again (`LaunchRead`).
    @Test func keptListComesBackAfterAFailedRead() async throws {
        let store = MemoryStore()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-dl-\(UUID().uuidString)")
        let folder = directory.appending(path: "Downloads")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: folder.appending(path: "kept.txt"))
        let keptID = UUID()
        await store.save(DownloadEntry(id: keptID, fileName: "kept.txt", sourceURL: nil, bytes: 4, finishedAt: Date()))
        // Every read fails until healed: the retry's own timer cannot read meanwhile.
        store.failingReads = .max

        let harness = try await Harness(downloadStore: store, directory: directory)
        defer { harness.cleanUp() }
        let coordinator = harness.pool.downloads
        await coordinator.load()
        #expect(coordinator.downloads.isEmpty, "not read yet")
        store.failingReads = 0
        await coordinator.listReadFinished()
        #expect(coordinator.downloads.map(\.id) == [keptID], "the kept download comes back after the retry")
        #expect(store.all.map(\.id) == [keptID], "a failed read drops no row")
    }

    /// A clear while a failed read waits for its retry empties the list for good: the retry
    /// does not bring back the rows the clear asked to remove, even when the clear's own delete
    /// failed and they are still there to read.
    @Test func aClearWhileTheReadWaitsKeepsTheListEmpty() async throws {
        let store = MemoryStore()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-dl-\(UUID().uuidString)")
        let folder = directory.appending(path: "Downloads")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: folder.appending(path: "kept.txt"))
        await store.save(DownloadEntry(id: UUID(), fileName: "kept.txt", sourceURL: nil, bytes: 4, finishedAt: Date()))
        store.failingReads = .max
        store.failsRemoveAll = true

        let harness = try await Harness(downloadStore: store, directory: directory)
        defer { harness.cleanUp() }
        let coordinator = harness.pool.downloads
        await coordinator.load()
        coordinator.forgetEnded()
        let reads = store.reads
        store.failingReads = 0
        await coordinator.listReadFinished()
        #expect(coordinator.downloads.isEmpty, "the cleared list stays empty after the retry")
        #expect(store.reads == reads, "nothing left to read after the clear")
        #expect(store.all.count == 1, "the clear's delete failed: the row is still there to read")
    }

    /// A clear that comes while the load is still emptying the staging folder, before its read:
    /// the rows the clear could not delete never come back either.
    @Test func aClearBeforeTheReadKeepsTheListEmpty() async throws {
        let store = MemoryStore()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-dl-\(UUID().uuidString)")
        let folder = directory.appending(path: "Downloads")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: folder.appending(path: "kept.txt"))
        await store.save(DownloadEntry(id: UUID(), fileName: "kept.txt", sourceURL: nil, bytes: 4, finishedAt: Date()))
        store.failsRemoveAll = true

        let harness = try await Harness(downloadStore: store, directory: directory)
        defer { harness.cleanUp() }
        let coordinator = harness.pool.downloads
        // The clear comes after the load began and before its read: once the staging folder is
        // emptied.
        coordinator.afterStagingForTests = { [weak coordinator] in coordinator?.forgetEnded() }
        await coordinator.load()
        #expect(coordinator.downloads.isEmpty, "the cleared list stays empty")
        #expect(store.all.count == 1, "the clear's delete failed: the row is still there to read")
    }

    @Test func clearListKeepsFilesAndDeleteFileRemovesIt() async throws {
        let store = MemoryStore()
        let harness = try await Harness(downloadStore: store, route: Self.route(flaky: Flaky()))
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/a")
        let first = try await download("/notes.txt", in: harness, tab: tab, count: 1)
        let second = try await download("/archive.zip", in: harness, tab: tab, count: 2)
        let firstFile = try #require(first.fileURL), secondFile = try #require(second.fileURL)

        second.deleteFile()
        try await waitUntil("row and file gone") {
            !harness.pool.downloads.downloads.contains { $0 === second } && !FileManager.default.fileExists(atPath: secondFile.path)
        }

        harness.pool.downloads.clearList()
        #expect(harness.pool.downloads.downloads.isEmpty)
        #expect(FileManager.default.fileExists(atPath: firstFile.path), "Clear List keeps the files")
        try await waitUntil("rows forgotten") { store.all.isEmpty }
    }

    /// A clear right after a finish is not undone by the finish's save still on its way.
    @Test func clearIsNotUndoneByASlowSave() async throws {
        let store = MemoryStore()
        store.saveDelay = .milliseconds(400)
        let harness = try await Harness(downloadStore: store, route: Self.route(flaky: Flaky()))
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/a")
        _ = try await download("/notes.txt", in: harness, tab: tab, count: 1)
        harness.pool.downloads.clearList()
        // The slow save and the clear both ran: the clear, queued last, wins.
        try await waitUntil("the slow save ran") { store.saves == 1 }
        await harness.pool.downloads.writesSettled()
        #expect(store.all.isEmpty)
    }

    /// Retry needs the tab open: a closed tab's failed row offers none.
    @Test func retryNeedsTheTabOpen() async throws {
        let harness = try await Harness(route: Self.route(flaky: Flaky()))
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/a")
        let failed = try await download("/flaky.zip", in: harness, tab: tab, count: 1)
        #expect(failed.canRetry)
        harness.pool.close(tab)
        #expect(!failed.canRetry)
        failed.retry()
        #expect(harness.pool.downloads.downloads.contains { $0 === failed }, "the row stays")
    }

    @Test func duplicateNamesGetANumber() async throws {
        let harness = try await Harness(route: Self.route(flaky: Flaky()))
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/a")
        let first = try await download("/notes.txt", in: harness, tab: tab, count: 1)
        let second = try await download("/notes.txt", in: harness, tab: tab, count: 2)
        #expect(first.fileURL?.lastPathComponent == "notes.txt")
        #expect(second.fileURL?.lastPathComponent == "notes 2.txt")
        #expect(second.filename == "notes 2.txt", "the row and the toast say the saved name")
    }

    /// D1: a file deleted in Files whose name a new download takes again. The old row goes
    /// before the name is picked, so it can neither open nor delete the new file; and a row
    /// whose path now holds another file deletes only its row.
    @Test func aNameFreedInFilesNeverLeavesAnOldRowOnTheNewFile() async throws {
        let store = MemoryStore()
        let harness = try await Harness(downloadStore: store, route: Self.route(flaky: Flaky()))
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/a")
        let old = try await download("/notes.txt", in: harness, tab: tab, count: 1)
        let oldFile = try #require(old.fileURL)
        // Deleted in Files, and Downloads not opened since.
        try FileManager.default.removeItem(at: oldFile)

        let new = try await download("/notes.txt", in: harness, tab: tab, count: 2)
        let newFile = try #require(new.fileURL)
        let rows = harness.pool.downloads.downloads
        #expect(!rows.contains { $0 === old }, "the row whose file was deleted is gone")
        #expect(rows.filter { $0.fileURL == newFile }.count == 1, "one row holds the new file")
        #expect(newFile.lastPathComponent == "notes.txt", "the freed name is used again")
        try await waitUntil("the old row is forgotten") { !store.all.contains { $0.id == old.id } }
    }

    /// D1: a name a row still holds is not reused, even when its file is gone and the row is
    /// still listed: the new file gets a number.
    @Test func aRowsNameIsNotReusedWhileTheRowHoldsIt() async throws {
        let harness = try await Harness(route: Self.route(flaky: Flaky()))
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/a")
        let first = try await download("/notes.txt", in: harness, tab: tab, count: 1)
        let firstFile = try #require(first.fileURL)
        // Replaced in Files by another file of that name: the row is still listed.
        try FileManager.default.removeItem(at: firstFile)
        try Data("theirs".utf8).write(to: firstFile)
        let second = try await download("/notes.txt", in: harness, tab: tab, count: 2)
        #expect(second.fileURL?.lastPathComponent == "notes 2.txt")
        // Delete File on the row: the file in its place is not the one it saved.
        first.deleteFile()
        try await waitUntil("row gone") { !harness.pool.downloads.downloads.contains { $0 === first } }
        #expect(try String(contentsOf: firstFile, encoding: .utf8) == "theirs", "the other file stays")
    }

    /// W17(b): emptying the staging folder at launch keeps a folder made after it began (a
    /// download that started meanwhile).
    @Test func launchCleanupKeepsAStagingFolderMadeAfterItBegan() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-st-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let old = folder.appending(path: UUID().uuidString), new = folder.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: old.path)
        let began = Date(timeIntervalSinceNow: -1)
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: true)
        await DownloadCoordinator.removeStaging(in: folder, keeping: [], madeBefore: began)
        #expect(!FileManager.default.fileExists(atPath: old.path), "an earlier launch's folder goes")
        #expect(FileManager.default.fileExists(atPath: new.path), "a download that just started keeps its folder")
    }

    @Test func failureLeavesNoFileAndRetryDownloadsAgain() async throws {
        let harness = try await Harness(route: Self.route(flaky: Flaky()))
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/a")
        let failed = try await download("/flaky.zip", in: harness, tab: tab, count: 1)
        guard case .failed = failed.state else {
            Issue.record("expected a failure: \(failed.state)")
            return
        }
        let folder = harness.pool.downloads.directory
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).isEmpty, "no partial file in Files")
        let staging = (try? FileManager.default.contentsOfDirectory(atPath: harness.directory.appending(path: "Partial").path)) ?? []
        #expect(staging.isEmpty, "the partial file is gone")
        #expect(failed.canRetry)

        failed.retry()
        #expect(!harness.pool.downloads.downloads.contains { $0 === failed }, "the retry takes the row's place")
        try await waitUntil("retried") { harness.host.endedDownloads.count >= 2 }
        let retried = harness.host.endedDownloads[1]
        #expect(retried.fileURL?.lastPathComponent == "flaky.zip")
    }

    @Test func privateDownloadsAreNeverKeptAndLeaveWithTheSession() async throws {
        let store = MemoryStore()
        let harness = try await Harness(downloadStore: store, route: Self.route(flaky: Flaky()))
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab(isPrivate: true)
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        let item = try await download("/notes.txt", in: harness, tab: tab, count: 1)
        #expect(item.isPrivate)
        #expect(item.fileURL != nil, "saved to the folder: the user asked for the file")
        #expect(harness.pool.downloads.downloads.contains { $0 === item }, "listed in the private session")
        try await Task.sleep(for: .milliseconds(300))
        #expect(store.all.isEmpty, "never kept")

        harness.pool.downloads.endPrivateSession()
        #expect(harness.pool.downloads.downloads.isEmpty)
    }

    @Test func forgetEndedEmptiesTheListAndTheStore() async throws {
        let store = MemoryStore()
        let harness = try await Harness(downloadStore: store, route: Self.route(flaky: Flaky()))
        defer { harness.cleanUp() }
        let tab = try await harness.loadedTab("/a")
        let item = try await download("/notes.txt", in: harness, tab: tab, count: 1)
        try await waitUntil("kept") { store.all.count == 1 }
        harness.pool.downloads.forgetEnded()
        #expect(harness.pool.downloads.downloads.isEmpty)
        try await waitUntil("store empty") { store.all.isEmpty }
        #expect(FileManager.default.fileExists(atPath: try #require(item.fileURL).path), "the file stays")
    }
}
#endif
