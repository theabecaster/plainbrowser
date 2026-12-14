import BrowserCore
import Foundation
import os
import PlainShared
import Storage
#if canImport(WidgetKit)
import WidgetKit
#endif

/// Asks WidgetKit to redraw Plain's widgets (the seam tests replace).
public protocol WidgetReloading: Sendable {
    func reloadWidgets()
}

#if canImport(WidgetKit)
/// WidgetKit's reload. Never in an isolated test run (`TestIsolation`): the owner's widgets read
/// the owner's App Group, which such a run never writes, so a reload would only redraw them.
public struct WidgetCenterReloader: WidgetReloading {
    public init() {}
    public func reloadWidgets() {
        guard !TestIsolation.isActive else { return }
        WidgetCenter.shared.reloadAllTimelines()
    }
}
#endif

/// An isolated run's widgets: nothing to reload.
public struct IsolatedWidgetReloader: WidgetReloading {
    public init() {}
    public func reloadWidgets() {}
}

/// Keeps the system's copies of the favorites in step with the database: the App Group file the
/// widgets and App Intents read, the Spotlight index, and the widgets' timelines. It follows the
/// favorites table (`AppDatabase.favoritesChanges`), so no writer has to remember to call it.
///
/// Only favorites leave the app: history stays out of Spotlight (`FixedChoices.spotlightIndexesHistory`)
/// and private tabs never reach any of this. Everything runs off the main thread, at background
/// priority, after launch.
///
/// Operations run one at a time, in order, each to its end (an actor alone would interleave them
/// at every `await`), so a clear can never put back a favorite a later change removed.
public actor SystemSync {
    private let makeFile: @Sendable () -> SharedFavoritesFile?
    private let makeIndexed: @Sendable () -> SharedFavoritesFile?
    /// Found on first use, on the actor: looking up the App Group folder asks the system.
    private lazy var file: SharedFavoritesFile? = makeFile()
    /// What Spotlight holds, written only after it took the list, so a failed index is retried
    /// on the next change or launch instead of being taken for done.
    private lazy var indexedFile: SharedFavoritesFile? = makeIndexed()
    private let index: any SpotlightIndexing
    private let widgets: any WidgetReloading
    private let onChange: @Sendable () -> Void
    private let log = Logger(subsystem: "dev.abrahamgonzalez.plainbrowser", category: "system")
    /// What the shared file and Spotlight hold now; nil until first read.
    private var shared: [SharedFavorite]?
    private var indexed: [SharedFavorite]?
    /// The operation running or last queued; the next waits for it.
    private var last: Task<Void, Never>?
    /// Fetches a never-visited favorite's icon; nil fetches nothing (an isolated test run).
    private let iconFetcher: (any SiteIconFetching)?
    private struct PendingIconFetch: Sendable {
        let url: URL
        let site: String
        let database: AppDatabase
    }

    /// Sites whose icon was fetched (or tried) in this launch: each is asked once.
    private var triedIconSites: Set<String> = []
    /// Bumped by a clear: a fetch started before it stores nothing.
    private var iconGeneration = 0
    /// Queued sites waiting for the single bounded background icon-fetch worker.
    private var pendingIconFetches: [PendingIconFetch] = []
    /// The single active background icon-fetch worker task, if any.
    private var iconFetchTask: Task<Void, Never>?

    /// - Parameters:
    ///   - file: the App Group file; nil where the group is not available (then only Spotlight).
    ///   - indexed: where the list Spotlight last took is remembered (next to `file`).
    ///   - icons: fetches the icon of a favorite's site that has none stored.
    ///   - onChange: after each change was written (the app updates its App Shortcuts' parameters).
    public init(
        file: @autoclosure @escaping @Sendable () -> SharedFavoritesFile?,
        indexed: @autoclosure @escaping @Sendable () -> SharedFavoritesFile? = nil,
        index: any SpotlightIndexing, widgets: any WidgetReloading, icons: (any SiteIconFetching)? = nil,
        onChange: @escaping @Sendable () -> Void = {}
    ) {
        makeFile = file
        makeIndexed = indexed
        self.index = index
        self.widgets = widgets
        iconFetcher = icons
        self.onChange = onChange
    }

    /// The app's sync: the App Group file, Spotlight and WidgetKit, or in an isolated test run
    /// (`TestIsolation`) the run's own folder (`AppGroup.containerURL`) with a Spotlight and
    /// widgets that keep nothing, so the owner's Spotlight, widgets and Shortcuts never see a test.
    /// `onChange` (the App Shortcuts' parameters) never runs in an isolated run either.
    public static func live(onChange: @escaping @Sendable () -> Void) -> SystemSync {
        let isolated = TestIsolation.isActive
        #if canImport(CoreSpotlight) && canImport(WidgetKit)
        let index: any SpotlightIndexing = isolated ? IsolatedSpotlightIndex() : CoreSpotlightIndex()
        let widgets: any WidgetReloading = isolated ? IsolatedWidgetReloader() : WidgetCenterReloader()
        #else
        let index: any SpotlightIndexing = IsolatedSpotlightIndex()
        let widgets: any WidgetReloading = IsolatedWidgetReloader()
        #endif
        var changed = onChange
        if isolated { changed = {} }
        // An isolated run fetches nothing: its favorites show the icons its own visits stored.
        return SystemSync(
            file: SharedFavoritesFile.shared, indexed: spotlightRecord, index: index, widgets: widgets,
            icons: isolated ? nil : LiveSiteIconFetcher(), onChange: changed
        )
    }

    /// What Spotlight last took, next to the shared file.
    private static var spotlightRecord: SharedFavoritesFile? {
        AppGroup.containerURL.map { SharedFavoritesFile(url: $0.appending(path: "spotlight.json")) }
    }

    /// Follows the favorites until the calling task is cancelled. Their site icons come from
    /// `database` (the icons the pages gave, `FaviconService`); a favorite whose site has none yet
    /// (never visited) has it fetched once, stored there for the app's lists too.
    public func follow(_ database: AppDatabase) async {
        for await favorites in database.favoritesChanges() {
            await apply(favorites.map { SharedFavorite(url: $0.url, title: $0.title) }, database: database)
        }
    }

    /// Writes `favorites` wherever they differ from what is there, with their icons from
    /// `database` in the shared file. On launch the files from last time are the reference, so an
    /// unchanged list costs two small reads and one icon lookup per favorite.
    func apply(_ favorites: [SharedFavorite], database: AppDatabase? = nil) async {
        latest = (favorites.map(\.withoutIcon), database)
        await serially { await self.write(favorites, database: database) }
        if let database { fetchMissingIcons(of: favorites, into: database) }
    }

    /// Clear History and Data: everything Plain gave Spotlight and iOS goes. Favorites stay in
    /// Plain (the clear keeps them), so they are indexed again right after, and their icons, which
    /// went with the stored ones, are fetched again.
    public func browsingDataCleared() async {
        await serially {
            await self.clearIndex()
            await self.dropIcons()
        }
        if let database = latest.database { fetchMissingIcons(of: latest.favorites, into: database) }
    }

    /// The list and database last applied: what an icon that arrives later is written into.
    private var latest: (favorites: [SharedFavorite], database: AppDatabase?) = ([], nil)

    /// Returns once every operation queued so far has ended, the list's icons, Spotlight, its
    /// record and any active background icon fetches included (tests: a write is seen in the
    /// shared file before the rest of it is done).
    func settled() async {
        while true {
            let pendingLast = last
            let pendingIcons = iconFetchTask
            if let pendingLast { await pendingLast.value }
            if let pendingIcons { await pendingIcons.value }
            if last == pendingLast && iconFetchTask == pendingIcons {
                break
            }
        }
    }

    private func serially(_ operation: @escaping @Sendable () async -> Void) async {
        let previous = last
        let task = Task {
            await previous?.value
            await operation()
        }
        last = task
        await task.value
    }

    private func write(_ favorites: [SharedFavorite], database: AppDatabase?) async {
        if shared == nil { shared = file?.read() }
        // No record means unknown (never indexed, or a replace failed), never "indexed empty".
        if indexed == nil { indexed = indexedFile?.readIfPresent() }
        // Spotlight takes names and pages; icons are the widgets' only.
        let plain = favorites.map(\.withoutIcon)
        writeShared(await withIcons(plain, from: database))
        if indexed != plain { await reindex(plain) }
    }

    private func writeShared(_ favorites: [SharedFavorite]) {
        guard shared != favorites else { return }
        do {
            try file?.write(favorites)
            // After the list that names them: a widget never finds an icon gone.
            file?.removeIcons(except: Set(favorites.compactMap(\.icon)))
        } catch {
            log.error("Shared favorites write failed: \(error.localizedDescription, privacy: .public)")
        }
        shared = favorites
        widgets.reloadWidgets()
        onChange()
    }

    /// `favorites` with the icon each site has in `database`, written next to the shared file.
    private func withIcons(_ favorites: [SharedFavorite], from database: AppDatabase?) async -> [SharedFavorite] {
        guard let database, let file else { return favorites }
        let uniqueSites = Set(favorites.compactMap(\.iconSite))
        guard !uniqueSites.isEmpty else { return favorites }
        let favicons = (try? await database.favicons(forHosts: uniqueSites)) ?? [:]
        var names: [String: String] = [:]
        names.reserveCapacity(favicons.count)
        for (site, favicon) in favicons {
            if let name = try? file.writeIcon(favicon.data) {
                names[site] = name
            }
        }
        var result = favorites
        for index in result.indices {
            if let site = result[index].iconSite {
                result[index].icon = names[site]
            }
        }
        return result
    }

    private func isCurrentIconGeneration(_ generation: Int) -> Bool {
        iconGeneration == generation
    }

    /// Enqueues, for the single background icon-fetch worker, each site in `favorites` that has
    /// not been tried yet in this launch (and again after a clear). The worker bounds network
    /// concurrency across all invocations (`FixedChoices.favoriteIconFetchConcurrency`) and saves
    /// results in bounded chunks (`FixedChoices.favoriteIconSaveBatchSize`), writing the latest
    /// list again as icons arrive. Outside the operation queue: a slow site never holds up a
    /// change or a clear.
    private func fetchMissingIcons(of favorites: [SharedFavorite], into database: AppDatabase) {
        guard iconFetcher != nil, file != nil else { return }
        var added = false
        for favorite in favorites {
            guard let site = favorite.iconSite, triedIconSites.insert(site).inserted else { continue }
            pendingIconFetches.append(PendingIconFetch(url: favorite.url, site: site, database: database))
            added = true
        }
        guard added else { return }
        startIconFetchWorkerIfNeeded()
    }

    private func startIconFetchWorkerIfNeeded() {
        guard iconFetchTask == nil, let iconFetcher else { return }
        let generation = iconGeneration
        iconFetchTask = Task(priority: .background) { [weak self] in
            guard let self else { return }
            await self.runIconFetchLoop(generation: generation, iconFetcher: iconFetcher)
        }
    }

    private func takePendingIconFetches(generation: Int) -> [PendingIconFetch] {
        guard iconGeneration == generation, !pendingIconFetches.isEmpty else { return [] }
        let batch = pendingIconFetches
        pendingIconFetches.removeAll(keepingCapacity: false)
        return batch
    }

    private func finishIconFetchWorkerIfDone(generation: Int) -> Bool {
        guard iconGeneration == generation else { return true }
        if !Task.isCancelled, !pendingIconFetches.isEmpty { return false }
        iconFetchTask = nil
        return true
    }

    private nonisolated func runIconFetchLoop(generation: Int, iconFetcher: any SiteIconFetching) async {
        let maxConcurrent = FixedChoices.favoriteIconFetchConcurrency
        let chunkSize = FixedChoices.favoriteIconSaveBatchSize

        while !Task.isCancelled, await isCurrentIconGeneration(generation) {
            var missing: [PendingIconFetch] = []
            var missingIndex = 0
            var pendingSaves: [(AppDatabase, Favicon)] = []
            pendingSaves.reserveCapacity(chunkSize)

            await withTaskGroup(of: (AppDatabase, String, Data)?.self) { group in
                var inFlight = 0
                while inFlight < maxConcurrent,
                      let item = await nextMissingIcon(buffer: &missing, index: &missingIndex, generation: generation) {
                    inFlight += 1
                    group.addTask {
                        guard !Task.isCancelled, await self.isCurrentIconGeneration(generation) else { return nil }
                        guard let data = await iconFetcher.icon(for: item.url) else { return nil }
                        return (item.database, item.site, data)
                    }
                }
                while let result = await group.next() {
                    inFlight -= 1
                    if let (database, site, data) = result,
                       !Task.isCancelled,
                       await isCurrentIconGeneration(generation) {
                        pendingSaves.append((database, Favicon(host: site, data: data, updatedAt: .now)))
                        if pendingSaves.count >= chunkSize {
                            let chunk = pendingSaves
                            pendingSaves.removeAll(keepingCapacity: true)
                            await persistIconChunk(chunk, generation: generation)
                        }
                    }
                    while inFlight < maxConcurrent,
                          let item = await nextMissingIcon(buffer: &missing, index: &missingIndex, generation: generation) {
                        inFlight += 1
                        group.addTask {
                            guard !Task.isCancelled, await self.isCurrentIconGeneration(generation) else { return nil }
                            guard let data = await iconFetcher.icon(for: item.url) else { return nil }
                            return (item.database, item.site, data)
                        }
                    }
                }
            }

            if !pendingSaves.isEmpty {
                await persistIconChunk(pendingSaves, generation: generation)
            }

            if await finishIconFetchWorkerIfDone(generation: generation) {
                break
            }
        }
    }

    private nonisolated func nextMissingIcon(
        buffer: inout [PendingIconFetch], index: inout Int, generation: Int
    ) async -> PendingIconFetch? {
        while index >= buffer.count {
            guard !Task.isCancelled, await isCurrentIconGeneration(generation) else { return nil }
            let pending = await takePendingIconFetches(generation: generation)
            guard !pending.isEmpty else { return nil }
            buffer = await filterMissingIconFetches(pending, generation: generation)
            index = 0
        }
        let next = buffer[index]
        index += 1
        return next
    }

    private nonisolated func filterMissingIconFetches(
        _ pending: [PendingIconFetch], generation: Int
    ) async -> [PendingIconFetch] {
        var groups: [(database: AppDatabase, items: [PendingIconFetch])] = []
        var groupIndex: [ObjectIdentifier: Int] = [:]
        for item in pending {
            let key = ObjectIdentifier(item.database)
            if let index = groupIndex[key] {
                groups[index].items.append(item)
            } else {
                groupIndex[key] = groups.count
                groups.append((item.database, [item]))
            }
        }
        var missing: [PendingIconFetch] = []
        for group in groups {
            guard !Task.isCancelled, await isCurrentIconGeneration(generation) else { return [] }
            let existing = (try? await group.database.cachedFaviconHosts(in: group.items.map(\.site))) ?? []
            for item in group.items where !existing.contains(item.site) {
                missing.append(item)
            }
        }
        return missing
    }

    private nonisolated func persistIconChunk(
        _ chunk: [(AppDatabase, Favicon)], generation: Int
    ) async {
        guard !chunk.isEmpty, !Task.isCancelled, await isCurrentIconGeneration(generation) else { return }
        var groups: [(database: AppDatabase, favicons: [Favicon])] = []
        var groupIndex: [ObjectIdentifier: Int] = [:]
        for (database, favicon) in chunk {
            let key = ObjectIdentifier(database)
            if let index = groupIndex[key] {
                groups[index].favicons.append(favicon)
            } else {
                groupIndex[key] = groups.count
                groups.append((database, [favicon]))
            }
        }
        for group in groups {
            guard !Task.isCancelled, await isCurrentIconGeneration(generation) else { return }
            do {
                // A visit may have stored the page's own icon meanwhile, or a clear run: that wins.
                if try await group.database.saveFaviconsIfMissing(group.favicons) {
                    guard !Task.isCancelled, await isCurrentIconGeneration(generation) else { return }
                    await rewriteLatest(from: group.database, generation: generation)
                }
            } catch {
                log.error("Saving favorite icons failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Writes the latest list again with the icons now stored, when it is still `database`'s and
    /// no clear invalidated this fetch generation.
    private func rewriteLatest(from database: AppDatabase, generation: Int) async {
        await serially {
            guard await self.iconGeneration == generation else { return }
            let (favorites, current) = await self.latest
            guard current === database else { return }
            await self.write(favorites, database: database)
        }
    }

    /// After a clear: the stored icons are gone, so the list loses them (they are fetched again
    /// after), and fetches from before the clear are cancelled and store nothing.
    private func dropIcons() async {
        iconGeneration += 1
        triedIconSites = []
        pendingIconFetches = []
        iconFetchTask?.cancel()
        iconFetchTask = nil
        guard let database = latest.database else { return }
        await write(latest.favorites, database: database)
    }

    private func clearIndex() async {
        do {
            try await index.deleteAll()
        } catch {
            log.error("Spotlight clear failed: \(error.localizedDescription, privacy: .public)")
        }
        await reindex((shared ?? file?.read() ?? []).map(\.withoutIcon))
    }

    private func reindex(_ favorites: [SharedFavorite]) async {
        // A replace that fails halfway leaves Spotlight unknown: forget the old record first, so
        // no later list is ever taken as already indexed.
        indexed = nil
        try? indexedFile.map { try FileManager.default.removeItem(at: $0.url) }
        do {
            try await index.replace(favorites.map(SpotlightItem.init), inDomain: SpotlightItem.favoritesDomain)
            indexed = favorites
            try indexedFile?.write(favorites)
        } catch {
            log.error("Spotlight index failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
