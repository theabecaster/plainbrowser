import BrowserCore
import Foundation
import PlainShared
import Storage
@testable import SystemSync
import Testing
#if canImport(CoreSpotlight)
import CoreSpotlight
#endif

/// Records the calls on Spotlight instead of touching it. The protocol has no call that adds
/// anything, so a test sees every call Plain makes there. It can fail the next clear, or hold the
/// first clear until `release()`, to test retries and ordering.
private actor FakeIndex: SpotlightClearing {
    enum Call: Equatable {
        case deleteAll
    }

    struct Failure: Error {}

    private(set) var calls: [Call] = []
    var failNext = false
    private var holdFirst = false
    private var held: CheckedContinuation<Void, Never>?
    private var isHolding = false

    init(holdFirst: Bool = false) {
        self.holdFirst = holdFirst
    }

    func setFailNext() { failNext = true }

    func deleteAll() async throws {
        calls.append(.deleteAll)
        if holdFirst {
            holdFirst = false
            isHolding = true
            await withCheckedContinuation { held = $0 }
        }
        if failNext {
            failNext = false
            throw Failure()
        }
    }

    var holding: Bool { isHolding && held != nil }

    func release() {
        held?.resume()
        held = nil
    }
}

private final class FakeWidgets: WidgetReloading, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var reloads: Int { lock.withLock { count } }
    func reloadWidgets() { lock.withLock { count += 1 } }
}

/// Answers with fixed icons by site and records which sites were asked.
private actor FakeIconFetcher: SiteIconFetching {
    let icons: [String: Data]
    private(set) var asked: [String] = []

    init(icons: [String: Data]) {
        self.icons = icons
    }

    func icon(for page: URL) async -> Data? {
        let site = page.host() ?? ""
        asked.append(site)
        return icons[site]
    }
}

/// Tracks peak concurrency and can hold selected hosts until released or cancelled.
private actor GatedIconFetcher: SiteIconFetching {
    private let icons: [String: Data]
    private var heldHosts: Set<String>
    private let releaseOnCancel: Bool
    private var waiters: [String: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)]] = [:]
    private var cancelledTokens: Set<UUID> = []
    private(set) var inFlight = 0
    private(set) var peakInFlight = 0
    private(set) var cancelledHosts: [String] = []
    private(set) var asked: [String] = []

    init(icons: [String: Data], heldHosts: Set<String> = [], releaseOnCancel: Bool = true) {
        self.icons = icons
        self.heldHosts = heldHosts
        self.releaseOnCancel = releaseOnCancel
    }

    func icon(for page: URL) async -> Data? {
        let site = page.host() ?? ""
        asked.append(site)
        inFlight += 1
        peakInFlight = max(peakInFlight, inFlight)
        defer { inFlight -= 1 }

        if heldHosts.contains(site) {
            let released = await waitUntilReleasedOrCancelled(site: site)
            guard released else { return nil }
        } else {
            await Task.yield()
        }
        return icons[site]
    }

    func release(_ site: String) {
        heldHosts.remove(site)
        guard let pending = waiters.removeValue(forKey: site) else { return }
        for waiter in pending {
            waiter.continuation.resume(returning: true)
        }
    }

    func releaseAll() {
        heldHosts.removeAll()
        let allWaiters = waiters
        waiters.removeAll()
        for pending in allWaiters.values {
            for waiter in pending {
                waiter.continuation.resume(returning: true)
            }
        }
    }

    private func waitUntilReleasedOrCancelled(site: String) async -> Bool {
        let token = UUID()
        let shouldReleaseOnCancel = releaseOnCancel
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if !heldHosts.contains(site) {
                    continuation.resume(returning: true)
                    return
                }
                if shouldReleaseOnCancel, (cancelledTokens.remove(token) != nil || Task.isCancelled) {
                    cancelledHosts.append(site)
                    continuation.resume(returning: false)
                    return
                }
                waiters[site, default: []].append((token, continuation))
            }
        } onCancel: {
            guard shouldReleaseOnCancel else { return }
            Task { await self.cancelWaiter(site: site, token: token) }
        }
    }

    private func cancelWaiter(site: String, token: UUID) {
        if var list = waiters[site], let index = list.firstIndex(where: { $0.id == token }) {
            let removed = list.remove(at: index)
            if list.isEmpty {
                waiters.removeValue(forKey: site)
            } else {
                waiters[site] = list
            }
            cancelledHosts.append(site)
            removed.continuation.resume(returning: false)
        } else {
            cancelledTokens.insert(token)
        }
    }
}

@Suite struct SystemSyncTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "SystemSync-\(UUID().uuidString)")
    private var file: SharedFavoritesFile { SharedFavoritesFile(url: folder.appending(path: "favorites.json")) }
    /// Where builds before 2026-12-18 remembered what Spotlight took.
    private var oldRecord: URL { folder.appending(path: "spotlight.json") }
    private var marker: URL { folder.appending(path: "spotlight-cleared") }

    private func favorite(_ name: String) -> SharedFavorite {
        SharedFavorite(url: URL(string: "https://\(name).example")!, title: name.uppercased())
    }

    /// Waits until `condition` holds; the observation delivers on the database's own queue. It
    /// returns as soon as the condition holds, so the deadline is only a guard against a hang:
    /// two seconds (the old one) ran out on test Macs at load averages of 50 to 400 and on the
    /// 3-core hosted runners (lane flaky-load, 2026-12-09).
    private func eventually(
        _ what: String, seconds: Double = 30, _ condition: @escaping () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("timed out waiting for \(what)")
    }

    @Test func followsEveryFavoritesWriter() async throws {
        let database = try AppDatabase.inMemory()
        let index = FakeIndex()
        let widgets = FakeWidgets()
        let file = file
        let sync = SystemSync(file: file, index: index, widgets: widgets)
        let following = Task { await sync.follow(database) }
        defer { following.cancel() }

        try await database.addFavorite(url: URL(string: "https://a.example")!, title: "A")
        try await eventually("A written") { file.read().map(\.title) == ["A"] }
        try await database.addFavorite(url: URL(string: "https://b.example")!, title: nil)
        try await eventually("b written") { file.read().map(\.title) == ["A", "b.example"] }
        try await database.removeFavorite(url: URL(string: "https://a.example")!)
        try await eventually("a removed") { file.read().map(\.title) == ["b.example"] }
        await sync.settled()
        #expect(widgets.reloads >= 3)
        // Spotlight gets nothing: the one call is the first follow's clear of older builds' items.
        #expect(await index.calls == [.deleteAll])
        try? FileManager.default.removeItem(at: folder)
    }

    /// The shared favorites carry their sites' icons: a visited site's from the database, a
    /// never-visited one's fetched once and stored there too.
    @Test func favoritesCarryTheirSiteIcons() async throws {
        let database = try AppDatabase.inMemory()
        let visited = Data("visited-icon".utf8)
        try await database.saveFavicon(Favicon(host: "a.example", data: visited, updatedAt: .now))
        let fetched = Data("fetched-icon".utf8)
        let fetcher = FakeIconFetcher(icons: ["b.example": fetched])
        let index = FakeIndex()
        let file = file
        let sync = SystemSync(file: file, index: index, widgets: FakeWidgets(), icons: fetcher)
        let following = Task { await sync.follow(database) }
        defer { following.cancel() }

        try await database.addFavorite(url: URL(string: "https://www.a.example/")!, title: "A")
        try await database.addFavorite(url: URL(string: "https://b.example/page")!, title: "B")
        try await database.addFavorite(url: URL(string: "https://c.example")!, title: "C")
        try await eventually("the icons") { file.read().map { $0.icon != nil } == [true, true, false] }
        let shared = file.read()
        #expect(file.iconData(for: shared[0]) == visited)
        #expect(file.iconData(for: shared[1]) == fetched)
        #expect(try await database.favicon(forHost: "b.example")?.data == fetched, "the app's lists get it too")

        // Another change asks no site twice.
        try await database.addFavorite(url: URL(string: "https://d.example")!, title: "D")
        try await eventually("d written") { file.read().count == 4 }
        // The fetch runs after the list is written, in the background.
        try await eventually("three sites asked") { await fetcher.asked.count >= 3 }
        #expect(await fetcher.asked.sorted() == ["b.example", "c.example", "d.example"])

        // An icon no favorite names any more goes.
        try await database.removeFavorite(url: URL(string: "https://www.a.example/")!)
        try await eventually("a removed") { file.read().count == 3 }
        // The icons go right after the list that stops naming them, in the same operation.
        await sync.settled()
        #expect(file.iconData(for: shared[0]) == nil)
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func batchedFaviconLookupAndMissingFetchesKeepExistingIcons() async throws {
        let database = try AppDatabase.inMemory()
        let existingIcon = Data("existing".utf8)
        try await database.saveFavicon(Favicon(host: "site0.example", data: existingIcon, updatedAt: .now))
        var remoteIcons: [String: Data] = ["site0.example": Data("stale".utf8)]
        for index in 1..<10 {
            remoteIcons["site\(index).example"] = Data("fetched-\(index)".utf8)
        }
        let fetcher = FakeIconFetcher(icons: remoteIcons)
        let file = file
        let sync = SystemSync(file: file, index: FakeIndex(), widgets: FakeWidgets(), icons: fetcher)
        let favorites = (0..<10).map { favorite("site\($0)") }
        await sync.apply(favorites, database: database)
        await sync.settled()
        let shared = file.read()
        #expect(shared.count == 10)
        #expect(shared.allSatisfy { $0.icon != nil })
        #expect(file.iconData(for: shared[0]) == existingIcon)
        for index in 1..<10 {
            #expect(file.iconData(for: shared[index]) == Data("fetched-\(index)".utf8))
        }
        // site0 already had a cached icon so it was never asked over the network.
        #expect(await fetcher.asked.sorted() == (1..<10).map { "site\($0).example" })
        // saveFaviconsIfMissing never overwrites an existing icon.
        let inserted = try await database.saveFaviconsIfMissing([
            Favicon(host: "site0.example", data: Data("overwrite".utf8), updatedAt: .now),
        ])
        #expect(!inserted)
        #expect(try await database.favicon(forHost: "site0.example")?.data == existingIcon)
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func iconFetchesStayBoundedAcrossRapidAppliesAndPersistInChunks() async throws {
        let database = try AppDatabase.inMemory()
        let chunk = FixedChoices.favoriteIconSaveBatchSize
        let total = chunk + 4
        var remoteIcons: [String: Data] = [:]
        for index in 0..<total {
            remoteIcons["site\(index).example"] = Data("icon-\(index)".utf8)
        }
        // Hold site0 so the worker stays active while the rest finish; at least one chunk must
        // persist to SQLite and the shared file before site0 completes.
        let fetcher = GatedIconFetcher(icons: remoteIcons, heldHosts: ["site0.example"])
        let file = file
        let sync = SystemSync(file: file, index: FakeIndex(), widgets: FakeWidgets(), icons: fetcher)
        let favorites = (0..<total).map { favorite("site\($0)") }
        for end in stride(from: 5, through: total, by: 5) {
            await sync.apply(Array(favorites.prefix(end)), database: database)
        }
        await sync.apply(favorites, database: database)

        let otherHosts = (1..<total).map { "site\($0).example" }
        try await eventually("first chunk persisted and written before slowest fetch finishes") {
            let cached = (try? await database.cachedFaviconHosts(in: otherHosts)) ?? []
            let sharedWithIcons = file.read().filter { $0.icon != nil }.count
            return cached.count >= chunk && sharedWithIcons >= chunk
        }
        let midShared = file.read()
        #expect(midShared.count == total)
        #expect(midShared.filter { $0.icon != nil }.count >= chunk)

        await fetcher.release("site0.example")
        await sync.settled()
        let finalShared = file.read()
        #expect(finalShared.count == total)
        #expect(finalShared.allSatisfy { $0.icon != nil })
        #expect(await fetcher.peakInFlight <= FixedChoices.favoriteIconFetchConcurrency)
        for index in 0..<total {
            #expect(file.iconData(for: finalShared[index]) == Data("icon-\(index)".utf8))
        }
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func clearingBrowsingDataCancelsInFlightIconFetchesAndRefetches() async throws {
        let database = try AppDatabase.inMemory()
        let iconData = Data("fresh-icon".utf8)
        let fetcher = GatedIconFetcher(icons: ["a.example": iconData], heldHosts: ["a.example"])
        let file = file
        let sync = SystemSync(file: file, index: FakeIndex(), widgets: FakeWidgets(), icons: fetcher)
        await sync.apply([favorite("a")], database: database)
        try await eventually("initial fetch started") { await fetcher.inFlight == 1 }

        await sync.browsingDataCleared()
        try await eventually("old fetch cancelled and new fetch started") {
            let cancelled = await fetcher.cancelledHosts
            let askedCount = await fetcher.asked.count
            return cancelled == ["a.example"] && askedCount >= 2
        }
        await fetcher.release("a.example")
        await sync.settled()
        let shared = file.read()
        #expect(shared.count == 1)
        #expect(file.iconData(for: shared[0]) == iconData)
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func newlyQueuedFetchesWakeIdleSlotsBehindASlowRequest() async throws {
        let database = try AppDatabase.inMemory()
        let chunk = FixedChoices.favoriteIconSaveBatchSize
        var remoteIcons: [String: Data] = ["slow.example": Data("slow".utf8)]
        var fastFavorites: [SharedFavorite] = []
        for index in 0..<chunk {
            remoteIcons["fast\(index).example"] = Data("fast-\(index)".utf8)
            fastFavorites.append(favorite("fast\(index)"))
        }
        let fetcher = GatedIconFetcher(icons: remoteIcons, heldHosts: ["slow.example"])
        let file = file
        let sync = SystemSync(file: file, index: FakeIndex(), widgets: FakeWidgets(), icons: fetcher)

        // Start with only one slow host so the remaining worker slots go idle.
        await sync.apply([favorite("slow")], database: database)
        try await eventually("slow fetch is in flight") { await fetcher.inFlight == 1 }

        // Enqueue a full chunk while slow.example is still blocked: idle slots must wake immediately
        // and persist the chunk without waiting for slow.example.
        await sync.apply([favorite("slow")] + fastFavorites, database: database)
        let fastHosts = (0..<chunk).map { "fast\($0).example" }
        try await eventually("fast hosts finish while slow host is still held") {
            let cached = (try? await database.cachedFaviconHosts(in: fastHosts)) ?? []
            return cached.count == chunk
        }
        #expect(await fetcher.inFlight == 1, "slow.example is still held")

        await fetcher.release("slow.example")
        await sync.settled()
        let shared = file.read()
        #expect(shared.count == chunk + 1)
        #expect(shared.allSatisfy { $0.icon != nil })
        #expect(file.iconData(for: shared[0]) == Data("slow".utf8))
        #expect(await fetcher.peakInFlight <= FixedChoices.favoriteIconFetchConcurrency)
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func repeatedClearsNeverOverlapIconFetchGenerations() async throws {
        let database = try AppDatabase.inMemory()
        let limit = FixedChoices.favoriteIconFetchConcurrency
        var remoteIcons: [String: Data] = [:]
        var held: Set<String> = []
        var favorites: [SharedFavorite] = []
        for index in 0..<limit {
            let host = "site\(index).example"
            remoteIcons[host] = Data("icon-\(index)".utf8)
            held.insert(host)
            favorites.append(favorite("site\(index)"))
        }
        // Hold fetches even after cancellation to simulate slow cooperative unwinding.
        let fetcher = GatedIconFetcher(icons: remoteIcons, heldHosts: held, releaseOnCancel: false)
        let file = file
        let sync = SystemSync(file: file, index: FakeIndex(), widgets: FakeWidgets(), icons: fetcher)

        await sync.apply(favorites, database: database)
        try await eventually("all worker slots full") { await fetcher.inFlight == limit }

        // Repeated clears while the first generation is still unwinding must not start overlapping
        // network requests that exceed the concurrency limit.
        await sync.browsingDataCleared()
        await sync.browsingDataCleared()
        #expect(await fetcher.peakInFlight == limit)
        #expect(await fetcher.asked.count == limit)

        // Once the cancelled generation unwinds, the latest generation fetches all icons cleanly.
        await fetcher.releaseAll()
        await sync.settled()
        #expect(await fetcher.peakInFlight <= limit)
        let shared = file.read()
        #expect(shared.count == limit)
        #expect(shared.allSatisfy { $0.icon != nil })
        for index in 0..<limit {
            #expect(file.iconData(for: shared[index]) == Data("icon-\(index)".utf8))
        }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Bug audit W13: a failed write was remembered as written, so the same list never reached
    /// the file. Now the next apply writes it.
    @Test func aFailedWriteIsWrittenAgain() async throws {
        let widgets = FakeWidgets()
        let sync = SystemSync(file: file, index: FakeIndex(), widgets: widgets)
        // A file where the folder should be: the write fails.
        try Data().write(to: folder)
        await sync.apply([favorite("a")])
        #expect(file.readIfPresent() == nil)
        #expect(widgets.reloads == 0, "nothing new for the widget to read")
        try FileManager.default.removeItem(at: folder)
        await sync.apply([favorite("a")])
        #expect(file.readIfPresent() == [favorite("a")])
        #expect(widgets.reloads == 1)
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func anUnchangedListTouchesNothing() async throws {
        let favorites = [favorite("a")]
        try file.write(favorites)
        let index = FakeIndex()
        let widgets = FakeWidgets()
        let sync = SystemSync(file: file, index: index, widgets: widgets)
        // Launch: the same list as last time.
        await sync.apply(favorites)
        #expect(widgets.reloads == 0)
        await sync.apply([])
        #expect(widgets.reloads == 1)
        #expect(await index.calls.isEmpty, "a change never reaches Spotlight")
        try? FileManager.default.removeItem(at: folder)
    }

    /// Owner, 2026-12-18: Plain's pages stay out of iPhone search. However the favorites change,
    /// Spotlight only ever gets emptied: the first follow's one-time clear, and nothing else. No
    /// record of what Spotlight holds is written either.
    @Test func noPageEverReachesSpotlight() async throws {
        #expect(FixedChoices.spotlightGetsNoPages)
        let database = try AppDatabase.inMemory()
        let index = FakeIndex()
        let file = file
        let sync = SystemSync(file: file, index: index, folder: folder, widgets: FakeWidgets(), build: "1")
        let following = Task { await sync.follow(database) }
        defer { following.cancel() }

        try await database.addFavorite(url: URL(string: "https://a.example")!, title: "A")
        try await database.addFavorite(url: URL(string: "https://b.example")!, title: "B")
        try await eventually("both written") { file.read().count == 2 }
        try await database.removeFavorite(url: URL(string: "https://a.example")!)
        try await eventually("a removed") { file.read().count == 1 }
        await sync.settled()
        #expect(await index.calls == [.deleteAll])
        #expect(!FileManager.default.fileExists(atPath: oldRecord.path(percentEncoded: false)))
        try? FileManager.default.removeItem(at: folder)
    }

    /// The first launch after the update empties Spotlight of what older builds put there, and
    /// their record goes; a second call in the launch (a profile switch's follow) or a later
    /// launch never clears again.
    @Test func olderBuildsSpotlightIsEmptiedOnce() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try SharedFavoritesFile(url: oldRecord).write([favorite("a")])
        let index = FakeIndex()
        let sync = SystemSync(file: file, index: index, folder: folder, widgets: FakeWidgets(), build: "1")
        await sync.clearOldSpotlightOnce()
        await sync.clearOldSpotlightOnce()
        #expect(await index.calls == [.deleteAll])
        #expect(!FileManager.default.fileExists(atPath: oldRecord.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: marker.path(percentEncoded: false)))

        let relaunched = SystemSync(file: file, index: index, folder: folder, widgets: FakeWidgets(), build: "1")
        await relaunched.clearOldSpotlightOnce()
        #expect(await index.calls == [.deleteAll], "the next launch finds it done")
        try? FileManager.default.removeItem(at: folder)
    }

    /// A clear Spotlight refuses leaves no marker: the next launch tries again, then stops.
    @Test func aFailedOneTimeClearIsRetriedNextLaunch() async throws {
        let index = FakeIndex()
        await index.setFailNext()
        let sync = SystemSync(file: file, index: index, folder: folder, widgets: FakeWidgets(), build: "1")
        await sync.clearOldSpotlightOnce()
        #expect(!FileManager.default.fileExists(atPath: marker.path(percentEncoded: false)))
        await sync.clearOldSpotlightOnce()
        #expect(await index.calls.count == 1, "once per launch, even after a failure")

        let relaunched = SystemSync(file: file, index: index, folder: folder, widgets: FakeWidgets(), build: "1")
        await relaunched.clearOldSpotlightOnce()
        #expect(FileManager.default.fileExists(atPath: marker.path(percentEncoded: false)))
        let again = SystemSync(file: file, index: index, folder: folder, widgets: FakeWidgets(), build: "1")
        await again.clearOldSpotlightOnce()
        #expect(await index.calls.count == 2)
        try? FileManager.default.removeItem(at: folder)
    }

    /// An update clears once more: an older build installed in between may have indexed again
    /// and stopped before writing its record.
    @Test func eachNewBuildClearsOnce() async throws {
        let index = FakeIndex()
        await SystemSync(file: file, index: index, folder: folder, widgets: FakeWidgets(), build: "1").clearOldSpotlightOnce()
        await SystemSync(file: file, index: index, folder: folder, widgets: FakeWidgets(), build: "1").clearOldSpotlightOnce()
        #expect(await index.calls.count == 1)
        await SystemSync(file: file, index: index, folder: folder, widgets: FakeWidgets(), build: "2").clearOldSpotlightOnce()
        await SystemSync(file: file, index: index, folder: folder, widgets: FakeWidgets(), build: "2").clearOldSpotlightOnce()
        #expect(await index.calls.count == 2)
        try? FileManager.default.removeItem(at: folder)
    }

    /// Clear History and Data empties Spotlight (whatever iOS kept of Plain's), keeps the
    /// favorites in the shared file, and puts nothing back in Spotlight.
    @Test func clearingBrowsingDataEmptiesSpotlightAndKeepsFavorites() async throws {
        let index = FakeIndex()
        let file = file
        let sync = SystemSync(file: file, index: index, widgets: FakeWidgets())
        await sync.apply([favorite("a")])
        await sync.browsingDataCleared()
        #expect(await index.calls == [.deleteAll])
        #expect(file.read() == [favorite("a")])
        try? FileManager.default.removeItem(at: folder)
    }

    /// Operations run one at a time: a removal queued while a clear waits on Spotlight never
    /// writes before the clear ends (an interleaved one would write at once), and lands last.
    @Test func aClearNeverPutsBackAFavoriteRemovedAfterIt() async throws {
        let index = FakeIndex(holdFirst: true)
        let file = file
        let sync = SystemSync(file: file, index: index, widgets: FakeWidgets())
        let database = try AppDatabase.inMemory()
        await sync.apply([favorite("a")], database: database)
        let clear = Task { await sync.browsingDataCleared() }
        try await eventually("the clear held") { await index.holding }
        let queuedBefore = await sync.queued
        let removal = Task { await sync.apply([]) }
        try await eventually("the removal queued") { await sync.queued == queuedBefore + 1 }
        await Task.yield()
        #expect(file.read() == [favorite("a")], "the removal waits for the clear")
        await index.release()
        _ = await (clear.value, removal.value)
        await sync.settled()
        #expect(file.read().isEmpty, "the removal lands last")
        try? FileManager.default.removeItem(at: folder)
    }

    /// The one-time clear held by Spotlight: a profile switch's follow asks again and adds no
    /// second clear; Clear History queued behind it runs its own clear after it, in order.
    @Test func aHeldOneTimeClearRunsOnceThenClearHistoryFollows() async throws {
        let index = FakeIndex(holdFirst: true)
        let sync = SystemSync(file: file, index: index, folder: folder, widgets: FakeWidgets(), build: "1")
        let first = Task { await sync.clearOldSpotlightOnce() }
        try await eventually("the one-time clear held") { await index.holding }
        await sync.clearOldSpotlightOnce()
        let queuedBefore = await sync.queued
        let clear = Task { await sync.browsingDataCleared() }
        try await eventually("Clear History queued") { await sync.queued == queuedBefore + 1 }
        await Task.yield()
        #expect(await index.calls == [.deleteAll], "nothing passes the held clear")
        await index.release()
        _ = await (first.value, clear.value)
        await sync.settled()
        #expect(await index.calls == [.deleteAll, .deleteAll])
        #expect(FileManager.default.fileExists(atPath: marker.path(percentEncoded: false)))
        try? FileManager.default.removeItem(at: folder)
    }

    /// An older build installed over this one indexes again and writes its record: the next
    /// launch of this one clears again, though the marker is there.
    @Test func anOlderBuildInBetweenIsClearedAgain() async throws {
        let index = FakeIndex()
        let sync = SystemSync(file: file, index: index, folder: folder, widgets: FakeWidgets(), build: "1")
        await sync.clearOldSpotlightOnce()
        try SharedFavoritesFile(url: oldRecord).write([favorite("a")])
        let relaunched = SystemSync(file: file, index: index, folder: folder, widgets: FakeWidgets(), build: "1")
        await relaunched.clearOldSpotlightOnce()
        #expect(await index.calls == [.deleteAll, .deleteAll])
        #expect(!FileManager.default.fileExists(atPath: oldRecord.path(percentEncoded: false)))
        let again = SystemSync(file: file, index: index, folder: folder, widgets: FakeWidgets(), build: "1")
        await again.clearOldSpotlightOnce()
        #expect(await index.calls.count == 2)
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func activitiesBecomeCommands() {
        let web = NSUserActivity(activityType: NSUserActivityTypeBrowsingWeb)
        web.webpageURL = URL(string: "https://example.com/page")
        #expect(SystemActivity.command(from: web) == .open(URL(string: "https://example.com/page")!))
        #if canImport(CoreSpotlight)
        // A result an older build put in Spotlight, tapped before the clear: Plain just opens.
        let result = NSUserActivity(activityType: CSSearchableItemActionType)
        result.userInfo = [CSSearchableItemActivityIdentifier: "favorite:https://a.example"]
        #expect(SystemActivity.command(from: result) == nil)
        #endif
        #expect(SystemActivity.command(from: NSUserActivity(activityType: "other")) == nil)
    }
}
