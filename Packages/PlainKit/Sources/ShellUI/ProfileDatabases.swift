import BrowserCore
import Foundation
import PerfSignposts
import Storage

/// Each profile's history database (docs/decisions.md, "Profiles, no tab groups"): Personal's is the main database; every other profile's
/// opens the first time it is needed, off the main thread, and stays open for the launch.
@MainActor
public final class ProfileDatabases {
    private let main: @Sendable () async -> AppDatabase?
    private let location: ProfileDataLocation
    private var opened: [ProfileID: Task<AppDatabase?, Never>] = [:]
    /// Never opened again: a late sync callback would make the folder anew.
    private var removed: Set<ProfileID> = []
    /// Removing the profile waits for its release.
    private var releasing: [ProfileID: Task<Void, Never>] = [:]
    /// Each opened database's daily upkeep. Removing the profile ends it first.
    private(set) var upkeep: [ProfileID: Task<Void, Never>] = [:]
    private let upkeepDelay: Duration

    /// - Parameters:
    ///   - main: the main database, once open.
    ///   - location: where the other profiles' databases live (a temporary folder, or memory, in
    ///     an isolated test run).
    ///   - upkeepDelay: how long after a database opens its daily upkeep runs, if due.
    public init(
        main: @escaping @Sendable () async -> AppDatabase?, location: ProfileDataLocation,
        upkeepDelay: Duration = FixedChoices.maintenanceLaunchDelay
    ) {
        self.main = main
        self.location = location
        self.upkeepDelay = upkeepDelay
    }

    /// Nil while the main database is not open or when it can't open.
    public func database(for id: ProfileID) async -> AppDatabase? {
        if id == Profile.defaultID { return await main() }
        guard !removed.contains(id) else { return nil }
        if let task = opened[id] { return await task.value }
        let location = location
        let task = Task<AppDatabase?, Never> {
            let signposter = Signposts.signposter
            let interval = signposter.beginInterval(Signposts.profileDataOpen, id: signposter.makeSignpostID())
            defer { signposter.endInterval(Signposts.profileDataOpen, interval) }
            let database = try? await location.open(id)
            // The main database has its own (`AppServices.openedDatabase`).
            if let database, !self.removed.contains(id) {
                self.upkeep[id] = database.scheduleDailyMaintenance(after: self.upkeepDelay)
            }
            return database
        }
        opened[id] = task
        let database = await task.value
        // A failed open is tried again next time.
        if database == nil, opened[id] == task { opened[id] = nil }
        return database
    }

    func openDatabases(of profiles: [ProfileID]) async -> [(ProfileID, AppDatabase)] {
        var databases: [(ProfileID, AppDatabase)] = []
        for id in profiles where id != Profile.defaultID {
            if let database = await database(for: id) { databases.append((id, database)) }
        }
        return databases
    }

    /// Every database already open, one after another, off the main thread; never opens one. A profile is checked again just before its release
    /// starts. `release` is for tests.
    func releaseMemory(_ release: @escaping @Sendable (AppDatabase) async -> Void = { await $0.releaseMemory() }) async {
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.databaseMemoryRelease, id: signposter.makeSignpostID())
        defer { signposter.endInterval(Signposts.databaseMemoryRelease, interval) }
        if let main = await main() { await release(main) }
        for id in Array(opened.keys) {
            guard let task = opened[id], !removed.contains(id), let database = await task.value,
                  !removed.contains(id), opened[id] == task
            else { continue }
            let running = Task { await release(database) }
            releasing[id] = running
            await running.value
            if releasing[id] == running { releasing[id] = nil }
        }
    }

    /// The caller has written what was queued for it (`LiveAddressBarData.forgetProfile`).
    func remove(_ id: ProfileID) async {
        guard id != Profile.defaultID else { return }
        removed.insert(id)
        let upkeep = upkeep.removeValue(forKey: id)
        upkeep?.cancel()
        // No release starts for it from now on; one already under way ends before its files go.
        await releasing[id]?.value
        let database = await opened.removeValue(forKey: id)?.value
        await upkeep?.value
        await database?.historyRecorder.flush()
        await location.remove(id)
    }

    /// Data of profiles no longer in the list. The list is read after the folders are found, so a profile made meanwhile keeps its data.
    func removeLeftovers(keeping profiles: () -> [ProfileID]) async {
        let stored = await location.storedProfiles()
        let live = Set(profiles())
        for id in stored where !live.contains(id) && opened[id] == nil {
            await location.remove(id)
        }
    }
}
