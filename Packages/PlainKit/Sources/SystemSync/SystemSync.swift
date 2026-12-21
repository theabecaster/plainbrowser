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
/// widgets and App Intents read, and the widgets' timelines. It follows the favorites table
/// (`AppDatabase.favoritesChanges`), so no writer has to remember to call it.
///
/// Nothing goes to Spotlight (`FixedChoices.spotlightGetsNoPages`): the sync only empties, once,
/// what older builds put there, and empties it again on Clear History and Data. Private tabs never
/// reach any of this. Everything runs off the main thread, at background priority, after launch.
///
/// Operations run one at a time, in order, each to its end (an actor alone would interleave them
/// at every `await`), so a clear can never put back a favorite a later change removed.
public actor SystemSync {
    private let makeFile: @Sendable () -> SharedFavoritesFile?
    /// Found on first use, on the actor: looking up the App Group folder asks the system.
    private lazy var file: SharedFavoritesFile? = makeFile()
    private let index: any SpotlightClearing
    private let makeFolder: @Sendable () -> URL?
    /// Empties what builds before 2026-12-18 put in Spotlight, once per installed build. Made on
    /// first use, on the actor, as `file` is: the App Group folder asks the system.
    private lazy var oldSpotlight = OldSpotlightCleanup(index: index, folder: makeFolder(), build: build)
    /// This app's build (`CFBundleVersion`): the clear runs again after each update.
    private let build: String
    private let widgets: any WidgetReloading
    private let log = Logger(subsystem: "dev.abrahamgonzalez.plainbrowser", category: "system")
    /// Whether this launch has checked for older builds' Spotlight items (`OldSpotlightCleanup`).
    private var oldSpotlightChecked = false
    /// What the shared file holds now; nil until first read.
    private var shared: [SharedFavorite]?
    /// The operation running or last queued; the next waits for it.
    private var last: Task<Void, Never>?
    /// Fetches a never-visited favorite's icon; nil fetches nothing (an isolated test run).
    private let iconFetcher: (any SiteIconFetching)?
    private struct PendingIconFetch: Sendable {
        let url: URL
        let site: String
        let database: AppDatabase
    }

    private struct IconFileRecord {
        let name: String
        let metadata: FaviconMetadata
    }

    private enum IconWork: Sendable {
        case fetch(PendingIconFetch)
        case filter([PendingIconFetch])
        case done
    }

    /// Sites whose icon was fetched (or tried) in this launch: each is asked once.
    private var triedIconSites: Set<String> = []
    /// Bumped by a clear: a fetch started before it stores nothing.
    private var iconGeneration = 0
    /// Queued sites waiting to be checked against SQLite and fetched by the bounded worker pool.
    private var pendingIconFetches: [PendingIconFetch] = []
    /// Filtered missing sites waiting for a free worker slot (FIFO via `readyIconFetchIndex`).
    private var readyIconFetches: [PendingIconFetch] = []
    private var readyIconFetchIndex = 0
    /// Number of workers currently checking a raw pending batch against SQLite.
    private var filteringPendingIconsCount = 0
    /// Total workers in the currently active pool (`0` when no pool is active).
    private var poolWorkerCount = 0
    /// Idle workers suspended until more work arrives, all workers drain, or cancellation occurs.
    private var idleIconWorkers: [(id: UUID, continuation: CheckedContinuation<IconWork, Never>)] = []
    /// Fetched icons buffered up to `FixedChoices.favoriteIconSaveBatchSize` before persisting.
    private var bufferedIconSaves: [(AppDatabase, Favicon)] = []
    /// The single active background icon-fetch worker task, if any.
    private var iconFetchTask: Task<Void, Never>?
    /// A cancelled prior generation still unwinding; any replacement awaits it first so global
    /// concurrency never exceeds `FixedChoices.favoriteIconFetchConcurrency`.
    private var drainingIconFetchTask: Task<Void, Never>?
    private var drainingIconFetchGeneration: Int?
    /// Database whose written icon filenames are cached in `knownIconFiles`.
    private var knownIconDatabase: AppDatabase?
    /// Cached icon filenames already written to `file.iconsDirectory`, keyed by host.
    private var knownIconFiles: [String: IconFileRecord] = [:]
    /// Newly written icon filenames waiting to be flushed into `favorites.json`.
    private var pendingSharedIconNames: [String: String] = [:]
    /// Cached host sets for `latest.favorites` so incremental icon updates stay O(1) per icon.
    private var latestIconSites: Set<String> = []
    private var latestWidgetIconSites: Set<String> = []

    /// - Parameters:
    ///   - file: the App Group file; nil where the group is not available.
    ///   - index: Spotlight, only ever emptied.
    ///   - folder: where the once-per-install Spotlight clear leaves its marker (the App Group).
    ///   - icons: fetches the icon of a favorite's site that has none stored.
    ///   - build: the app's build, written in the marker.
    public init(
        file: @autoclosure @escaping @Sendable () -> SharedFavoritesFile?,
        index: any SpotlightClearing, folder: @autoclosure @escaping @Sendable () -> URL? = nil,
        widgets: any WidgetReloading,
        icons: (any SiteIconFetching)? = nil,
        build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    ) {
        makeFile = file
        self.build = build
        self.index = index
        makeFolder = folder
        self.widgets = widgets
        iconFetcher = icons
    }

    /// The app's sync: the App Group file and WidgetKit, or in an isolated test run
    /// (`TestIsolation`) the run's own folder (`AppGroup.containerURL`) with a Spotlight and
    /// widgets that do nothing, so the owner's Spotlight and widgets never see a test.
    public static func live() -> SystemSync {
        let isolated = TestIsolation.isActive
        #if canImport(CoreSpotlight) && canImport(WidgetKit)
        let index: any SpotlightClearing = isolated ? IsolatedSpotlightIndex() : CoreSpotlightIndex()
        let widgets: any WidgetReloading = isolated ? IsolatedWidgetReloader() : WidgetCenterReloader()
        #else
        let index: any SpotlightClearing = IsolatedSpotlightIndex()
        let widgets: any WidgetReloading = IsolatedWidgetReloader()
        #endif
        // An isolated run fetches nothing: its favorites show the icons its own visits stored.
        return SystemSync(
            file: SharedFavoritesFile.shared, index: index, folder: AppGroup.containerURL, widgets: widgets,
            icons: isolated ? nil : LiveSiteIconFetcher()
        )
    }

    /// Follows the favorites until the calling task is cancelled. Their site icons come from
    /// `database` (the icons the pages gave, `FaviconService`); a favorite whose site has none yet
    /// (never visited) has it fetched once, stored there for the app's lists too. The first follow
    /// of a launch first empties what older builds put in Spotlight, once per installed build.
    public func follow(_ database: AppDatabase) async {
        await clearOldSpotlightOnce()
        for await favorites in database.favoritesChanges() {
            await apply(favorites.map { SharedFavorite(url: $0.url, title: $0.title) }, database: database)
        }
    }

    /// Writes `favorites` wherever they differ from what is there, with their icons from
    /// `database` in the shared file. On launch the file from last time is the reference, so an
    /// unchanged list costs one small read and one icon lookup per favorite.
    func apply(_ favorites: [SharedFavorite], database: AppDatabase? = nil) async {
        await serially {
            await self.applySerially(favorites, database: database)
        }
    }

    private func applySerially(_ favorites: [SharedFavorite], database: AppDatabase?) async {
        let plain = favorites.map(\.withoutIcon)
        latest = (plain, database)
        latestIconSites = Set(plain.compactMap(\.iconSite))
        latestWidgetIconSites = Set(plain.prefix(SearchWidgetContent.favoriteSlots).compactMap(\.iconSite))
        await write(plain, database: database)
        if let database {
            fetchMissingIcons(of: plain, into: database)
        }
    }

    /// Builds before 2026-12-18 put the favorites in Spotlight: empty it, once per installed build
    /// (`OldSpotlightCleanup`), checked once per launch. In order with every other operation.
    func clearOldSpotlightOnce() async {
        guard !oldSpotlightChecked else { return }
        oldSpotlightChecked = true
        await serially {
            await self.runOldSpotlightCleanup()
        }
    }

    private func runOldSpotlightCleanup() async {
        do {
            try await oldSpotlight.runIfNeeded()
        } catch {
            log.error("Spotlight clear failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Clear History and Data: anything iOS kept of Plain's (Spotlight, saved activities) goes.
    /// Favorites stay in Plain (the clear keeps them); their icons, which went with the stored
    /// ones, are fetched again.
    public func browsingDataCleared() async {
        await serially {
            await self.clearIndex()
            await self.dropIcons()
            await self.refetchLatestIconsAfterClear()
        }
    }

    private func refetchLatestIconsAfterClear() {
        if let database = latest.database {
            fetchMissingIcons(of: latest.favorites, into: database)
        }
    }

    /// The list and database last applied: what an icon that arrives later is written into.
    private var latest: (favorites: [SharedFavorite], database: AppDatabase?) = ([], nil)

    /// Returns once every operation queued so far has ended, the list's icons and any active
    /// background icon fetches included (tests: a write is seen in the shared file before the rest
    /// of it is done).
    func settled() async {
        while true {
            let pendingLast = last
            let pendingDraining = drainingIconFetchTask
            let pendingIcons = iconFetchTask
            if let pendingLast { await pendingLast.value }
            if let pendingDraining { await pendingDraining.value }
            if let pendingIcons { await pendingIcons.value }
            if last == pendingLast && drainingIconFetchTask == pendingDraining && iconFetchTask == pendingIcons {
                break
            }
        }
    }

    /// How many operations were queued so far (tests: a competing call reached the queue).
    private(set) var queued = 0

    private func serially(_ operation: @escaping @Sendable () async -> Void) async {
        queued += 1
        let previous = last
        let task = Task {
            await previous?.value
            await operation()
        }
        last = task
        await task.value
    }

    private func write(_ favorites: [SharedFavorite], database: AppDatabase?) async {
        // An unreadable file is unknown, not empty: an empty list is written to it, not skipped.
        if shared == nil { shared = file?.readIfPresent() }
        writeShared(await withIcons(favorites.map(\.withoutIcon), from: database))
    }

    private func writeShared(_ favorites: [SharedFavorite]) {
        let hadPendingIconFiles = !pendingSharedIconNames.isEmpty
        pendingSharedIconNames.removeAll(keepingCapacity: false)
        let kept = Set(favorites.compactMap(\.icon))
        if shared == favorites {
            if hadPendingIconFiles {
                file?.removeIcons(except: kept)
                knownIconFiles = knownIconFiles.filter { kept.contains($0.value.name) }
            }
            return
        }
        do {
            try file?.write(favorites)
            // After the list that names them: a widget never finds an icon gone.
            file?.removeIcons(except: kept)
        } catch {
            log.error("Shared favorites write failed: \(error.localizedDescription, privacy: .public)")
            // Not written: the file holds what it held, so the next change (or the same list
            // again) writes it (bug audit W13).
            shared = nil
            return
        }
        knownIconFiles = knownIconFiles.filter { kept.contains($0.value.name) }
        shared = favorites
        widgets.reloadWidgets()
    }

    /// `favorites` with the icon each site has in `database`, written next to the shared file.
    /// Reads only lightweight metadata first and loads missing or changed PNG blobs in bounded
    /// chunks (`FixedChoices.favoriteIconSaveBatchSize`), so peak PNG memory stays small even for
    /// thousands of favorites.
    private func withIcons(_ favorites: [SharedFavorite], from database: AppDatabase?) async -> [SharedFavorite] {
        guard let database, let file else { return favorites }
        if knownIconDatabase !== database {
            knownIconDatabase = database
            knownIconFiles.removeAll(keepingCapacity: false)
            pendingSharedIconNames.removeAll(keepingCapacity: false)
        }
        let uniqueSites = Set(favorites.compactMap(\.iconSite))
        guard !uniqueSites.isEmpty else { return favorites }

        let metadata = (try? await database.faviconMetadata(forHosts: uniqueSites)) ?? [:]
        var sitesToLoad: [String] = []
        for (site, meta) in metadata {
            if knownIconFiles[site]?.metadata != meta {
                sitesToLoad.append(site)
            }
        }
        if !sitesToLoad.isEmpty {
            let chunkSize = FixedChoices.favoriteIconSaveBatchSize
            var start = 0
            while start < sitesToLoad.count {
                let end = min(start + chunkSize, sitesToLoad.count)
                let slice = sitesToLoad[start..<end]
                let favicons = (try? await database.favicons(forHosts: slice)) ?? [:]
                for (site, favicon) in favicons {
                    if let name = try? file.writeIcon(favicon.data) {
                        let actualMeta = FaviconMetadata(updatedAt: favicon.updatedAt, byteCount: favicon.data.count)
                        knownIconFiles[site] = IconFileRecord(name: name, metadata: actualMeta)
                    }
                }
                start = end
            }
        }

        var result = favorites
        for index in result.indices {
            if let site = result[index].iconSite,
               metadata[site] != nil,
               let record = knownIconFiles[site] {
                result[index].icon = record.name
            }
        }
        return result
    }

    private func isCurrentIconGeneration(_ generation: Int) -> Bool {
        iconGeneration == generation
    }

    /// Enqueues, for the single bounded background icon-fetch worker pool, each site in `favorites`
    /// that has not been tried yet in this launch (and again after a clear). The pool bounds
    /// network concurrency across all invocations and clears (`FixedChoices.favoriteIconFetchConcurrency`),
    /// immediately wakes idle slots when new favorites arrive, and persists results in bounded
    /// chunks (`FixedChoices.favoriteIconSaveBatchSize`) while updating only affected icon files.
    private func fetchMissingIcons(of favorites: [SharedFavorite], into database: AppDatabase) {
        guard iconFetcher != nil, file != nil else { return }
        var added = false
        for favorite in favorites {
            guard let site = favorite.iconSite, triedIconSites.insert(site).inserted else { continue }
            if knownIconDatabase === database, knownIconFiles[site] != nil { continue }
            pendingIconFetches.append(PendingIconFetch(url: favorite.url, site: site, database: database))
            added = true
        }
        guard added else { return }
        wakeIdleIconWorkersIfPossible()
        startIconFetchWorkerIfNeeded()
    }

    private func startIconFetchWorkerIfNeeded() {
        guard iconFetchTask == nil, let iconFetcher else { return }
        let generation = iconGeneration
        let previous = drainingIconFetchTask
        iconFetchTask = Task(priority: .background) { [weak self] in
            // Wait for any cancelled previous generation to finish unwinding before starting new
            // network requests so global concurrency stays strictly bounded across clears.
            await previous?.value
            guard let self else { return }
            await self.runIconFetchLoop(generation: generation, iconFetcher: iconFetcher)
        }
    }

    private func beginIconFetchPool(generation: Int, workerCount: Int) -> Bool {
        guard iconGeneration == generation, !Task.isCancelled else { return false }
        guard !pendingIconFetches.isEmpty || readyIconFetchIndex < readyIconFetches.count else { return false }
        poolWorkerCount = workerCount
        return true
    }

    private func wakeAllIdleIconWorkers(with work: IconWork) {
        guard !idleIconWorkers.isEmpty else { return }
        let waiters = idleIconWorkers
        idleIconWorkers.removeAll(keepingCapacity: false)
        for waiter in waiters {
            waiter.continuation.resume(returning: work)
        }
    }

    private func wakeIdleIconWorkersIfPossible() {
        while !idleIconWorkers.isEmpty, readyIconFetchIndex < readyIconFetches.count {
            let item = readyIconFetches[readyIconFetchIndex]
            readyIconFetchIndex += 1
            let waiter = idleIconWorkers.removeFirst()
            waiter.continuation.resume(returning: .fetch(item))
        }
        if readyIconFetchIndex >= readyIconFetches.count && !readyIconFetches.isEmpty {
            readyIconFetches.removeAll(keepingCapacity: false)
            readyIconFetchIndex = 0
        }
        if !idleIconWorkers.isEmpty, !pendingIconFetches.isEmpty {
            let batch = pendingIconFetches
            pendingIconFetches.removeAll(keepingCapacity: false)
            filteringPendingIconsCount += 1
            let waiter = idleIconWorkers.removeFirst()
            waiter.continuation.resume(returning: .filter(batch))
        }
    }

    private func cancelIdleIconWorker(id: UUID) {
        guard let index = idleIconWorkers.firstIndex(where: { $0.id == id }) else { return }
        let removed = idleIconWorkers.remove(at: index)
        removed.continuation.resume(returning: .done)
    }

    private func nextIconWork(generation: Int) async -> IconWork {
        guard iconGeneration == generation, !Task.isCancelled else { return .done }

        if readyIconFetchIndex < readyIconFetches.count {
            let item = readyIconFetches[readyIconFetchIndex]
            readyIconFetchIndex += 1
            if readyIconFetchIndex >= readyIconFetches.count {
                readyIconFetches.removeAll(keepingCapacity: false)
                readyIconFetchIndex = 0
            }
            return .fetch(item)
        }

        if !pendingIconFetches.isEmpty {
            let batch = pendingIconFetches
            pendingIconFetches.removeAll(keepingCapacity: false)
            filteringPendingIconsCount += 1
            return .filter(batch)
        }

        if filteringPendingIconsCount == 0 && idleIconWorkers.count + 1 >= poolWorkerCount {
            wakeAllIdleIconWorkers(with: .done)
            return .done
        }

        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard iconGeneration == generation, !Task.isCancelled else {
                    continuation.resume(returning: .done)
                    return
                }
                idleIconWorkers.append((token, continuation))
            }
        } onCancel: {
            Task { await self.cancelIdleIconWorker(id: token) }
        }
    }

    private func enqueueReadyIconFetches(_ missing: [PendingIconFetch], generation: Int) {
        guard iconGeneration == generation else { return }
        filteringPendingIconsCount = max(0, filteringPendingIconsCount - 1)
        if !missing.isEmpty {
            readyIconFetches.append(contentsOf: missing)
        }
        wakeIdleIconWorkersIfPossible()
    }

    private func bufferFetchedIcon(
        database: AppDatabase, favicon: Favicon, generation: Int
    ) -> [(AppDatabase, Favicon)]? {
        guard iconGeneration == generation, !Task.isCancelled else { return nil }
        bufferedIconSaves.append((database, favicon))
        guard bufferedIconSaves.count >= FixedChoices.favoriteIconSaveBatchSize else { return nil }
        let chunk = bufferedIconSaves
        bufferedIconSaves.removeAll(keepingCapacity: true)
        return chunk
    }

    private func takeRemainingBufferedIconSaves(generation: Int) -> [(AppDatabase, Favicon)] {
        guard iconGeneration == generation, !Task.isCancelled, !bufferedIconSaves.isEmpty else { return [] }
        let chunk = bufferedIconSaves
        bufferedIconSaves.removeAll(keepingCapacity: false)
        return chunk
    }

    private func finishOrRestartIconFetchPool(generation: Int) -> Bool {
        guard iconGeneration == generation else {
            if drainingIconFetchGeneration == generation {
                drainingIconFetchTask = nil
                drainingIconFetchGeneration = nil
            }
            return true
        }
        poolWorkerCount = 0
        if !Task.isCancelled, (!pendingIconFetches.isEmpty || readyIconFetchIndex < readyIconFetches.count) {
            return false
        }
        iconFetchTask = nil
        return true
    }

    private func cleanupIconFetchPool(generation: Int) {
        if iconGeneration == generation {
            poolWorkerCount = 0
            wakeAllIdleIconWorkers(with: .done)
            iconFetchTask = nil
        }
        if drainingIconFetchGeneration == generation {
            drainingIconFetchTask = nil
            drainingIconFetchGeneration = nil
        }
    }

    private nonisolated func runIconFetchLoop(generation: Int, iconFetcher: any SiteIconFetching) async {
        let maxConcurrent = FixedChoices.favoriteIconFetchConcurrency
        while !Task.isCancelled, await beginIconFetchPool(generation: generation, workerCount: maxConcurrent) {
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<maxConcurrent {
                    group.addTask {
                        await self.runIconFetchWorker(generation: generation, iconFetcher: iconFetcher)
                    }
                }
            }
            let remaining = await takeRemainingBufferedIconSaves(generation: generation)
            if !remaining.isEmpty {
                await persistIconChunk(remaining, generation: generation)
            }
            await flushPendingIconsIfNeeded(generation: generation)
            if await finishOrRestartIconFetchPool(generation: generation) {
                return
            }
        }
        await cleanupIconFetchPool(generation: generation)
    }

    private nonisolated func runIconFetchWorker(generation: Int, iconFetcher: any SiteIconFetching) async {
        while !Task.isCancelled {
            guard let item = await nextIconFetchItem(generation: generation) else { break }
            guard !Task.isCancelled, await isCurrentIconGeneration(generation) else { break }
            if let data = await iconFetcher.icon(for: item.url) {
                if let chunk = await bufferFetchedIcon(
                    database: item.database,
                    favicon: Favicon(host: item.site, data: data, updatedAt: .now),
                    generation: generation
                ) {
                    await persistIconChunk(chunk, generation: generation)
                }
            }
        }
    }

    private nonisolated func nextIconFetchItem(generation: Int) async -> PendingIconFetch? {
        while !Task.isCancelled {
            switch await nextIconWork(generation: generation) {
            case .fetch(let item):
                return item
            case .filter(let pending):
                let missing = await filterMissingIconFetches(pending, generation: generation)
                await enqueueReadyIconFetches(missing, generation: generation)
            case .done:
                return nil
            }
        }
        return nil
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
                let inserted = try await group.database.insertMissingFavicons(group.favicons)
                guard !Task.isCancelled, await isCurrentIconGeneration(generation) else { return }
                var updates: [(favicon: Favicon, metadata: FaviconMetadata)] = []
                updates.reserveCapacity(group.favicons.count)
                var beatenHosts: [String] = []
                for favicon in group.favicons {
                    if let meta = inserted[favicon.host] {
                        updates.append((favicon, meta))
                    } else {
                        beatenHosts.append(favicon.host)
                    }
                }
                if !beatenHosts.isEmpty {
                    let winners = (try? await group.database.favicons(forHosts: beatenHosts)) ?? [:]
                    for (_, winner) in winners {
                        let meta = FaviconMetadata(updatedAt: winner.updatedAt, byteCount: winner.data.count)
                        updates.append((winner, meta))
                    }
                }
                guard !updates.isEmpty else { continue }
                await applyFetchedIcons(updates, from: group.database, generation: generation)
            } catch {
                log.error("Saving favorite icons failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Writes only the newly persisted chunk's PNG files and updates affected icon references in
    /// place without reloading or re-hashing unrelated cached icons.
    private func applyFetchedIcons(
        _ updates: [(favicon: Favicon, metadata: FaviconMetadata)],
        from database: AppDatabase,
        generation: Int
    ) async {
        await serially {
            await self.applyFetchedIconsSerially(updates, from: database, generation: generation)
        }
    }

    private func applyFetchedIconsSerially(
        _ updates: [(favicon: Favicon, metadata: FaviconMetadata)],
        from database: AppDatabase,
        generation: Int
    ) {
        guard iconGeneration == generation,
              latest.database === database,
              let file
        else { return }
        if knownIconDatabase !== database {
            knownIconDatabase = database
            knownIconFiles.removeAll(keepingCapacity: false)
            pendingSharedIconNames.removeAll(keepingCapacity: false)
        }
        var widgetSlotUpdated = false
        for (favicon, metadata) in updates where latestIconSites.contains(favicon.host) {
            guard let name = try? file.writeIcon(favicon.data) else { continue }
            knownIconFiles[favicon.host] = IconFileRecord(name: name, metadata: metadata)
            pendingSharedIconNames[favicon.host] = name
            if latestWidgetIconSites.contains(favicon.host) {
                widgetSlotUpdated = true
            }
        }
        let flushThreshold = max(FixedChoices.favoriteIconSaveBatchSize, latest.favorites.count / 8)
        if widgetSlotUpdated || pendingSharedIconNames.count >= flushThreshold {
            flushPendingSharedIconsSerially()
        }
    }

    private func flushPendingIconsIfNeeded(generation: Int) async {
        await serially {
            await self.flushPendingSharedIconsIfCurrent(generation: generation)
        }
    }

    private func flushPendingSharedIconsIfCurrent(generation: Int) {
        guard iconGeneration == generation else { return }
        flushPendingSharedIconsSerially()
    }

    private func flushPendingSharedIconsSerially() {
        guard !pendingSharedIconNames.isEmpty, let file else { return }
        // After a failed write the file is unknown: whatever this writes, the widget reads again.
        let afterFailure = shared == nil
        var updated = shared ?? latest.favorites
        var changed = false
        var replacedExistingIcon = false
        var widgetChanged = afterFailure
        for index in updated.indices {
            guard let site = updated[index].iconSite,
                  let name = pendingSharedIconNames[site],
                  updated[index].icon != name
            else { continue }
            if updated[index].icon != nil {
                replacedExistingIcon = true
            }
            updated[index].icon = name
            changed = true
            if index < SearchWidgetContent.favoriteSlots {
                widgetChanged = true
            }
        }
        pendingSharedIconNames.removeAll(keepingCapacity: false)
        guard changed else { return }
        do {
            try file.write(updated)
            if replacedExistingIcon {
                let kept = Set(updated.compactMap(\.icon))
                file.removeIcons(except: kept)
                knownIconFiles = knownIconFiles.filter { kept.contains($0.value.name) }
            }
        } catch {
            log.error("Shared favorites write failed: \(error.localizedDescription, privacy: .public)")
            shared = nil
            return
        }
        shared = updated
        if widgetChanged {
            widgets.reloadWidgets()
        }
    }

    /// After a clear: the stored icons are gone, so the list loses them (they are fetched again
    /// after), and fetches from before the clear are cancelled and store nothing.
    private func dropIcons() async {
        let previousGeneration = iconGeneration
        iconGeneration += 1
        triedIconSites = []
        pendingIconFetches = []
        readyIconFetches = []
        readyIconFetchIndex = 0
        filteringPendingIconsCount = 0
        poolWorkerCount = 0
        bufferedIconSaves = []
        knownIconFiles = [:]
        wakeAllIdleIconWorkers(with: .done)
        if let current = iconFetchTask {
            current.cancel()
            drainingIconFetchTask = current
            drainingIconFetchGeneration = previousGeneration
            iconFetchTask = nil
        }
        guard let database = latest.database else {
            if !pendingSharedIconNames.isEmpty {
                pendingSharedIconNames.removeAll(keepingCapacity: false)
                let kept = Set((shared ?? []).compactMap(\.icon))
                file?.removeIcons(except: kept)
            }
            return
        }
        await write(latest.favorites, database: database)
    }

    private func clearIndex() async {
        do {
            try await index.deleteAll()
        } catch {
            log.error("Spotlight clear failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
