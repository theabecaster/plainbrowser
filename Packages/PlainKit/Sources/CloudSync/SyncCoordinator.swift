import BrowserCore
import CloudKit
import Foundation
import PerfSignposts
import Storage

/// A profile as another device sent it.
public struct RemoteProfile: Sendable, Hashable {
    public var id: ProfileID
    public var name: String
    public var position: Int

    public init(id: ProfileID, name: String, position: Int) {
        self.id = id
        self.name = name
        self.position = position
    }
}

/// What sync asks of the app. The profile list belongs to `TabStore` (one owner), so profile
/// changes from other devices go through the app, never straight to the database.
public protocol SyncHost: AnyObject, Sendable {
    /// Profiles made or renamed on another device. Returns whether the profile list is on disk
    /// with them (false: the engine's state is not saved, so they are fetched again).
    func applyRemoteProfiles(_ profiles: [RemoteProfile]) async -> Bool
    /// A profile deleted on another device: delete it here with its data, as Delete Profile does.
    /// Returns whether its deletion is on disk.
    @discardableResult
    func deleteRemoteProfile(_ id: ProfileID) async -> Bool
    /// The ids of the profiles there are now.
    func profileIDs() async -> [ProfileID]
    /// The database of `id` (Personal's is the main one); nil for a profile deleted meanwhile.
    func database(for id: ProfileID) async -> AppDatabase?
    /// Other devices' tabs changed (menus read them when they open; nothing to redraw).
    func otherDevicesChanged() async
    /// iCloud is full: the one sync state that needs the user.
    func iCloudFull() async
    /// Sync started (true) or stopped (false): Clear History's wording follows it.
    func syncRunning(_ running: Bool) async
}

/// How the coordinator hands work to CloudKit: CKSyncEngine's pending changes in the app
/// (`CloudKitSync`), a recorder in tests.
public protocol SyncTransport: AnyObject, Sendable {
    /// A sign-out ended this engine (the next account gets its own): an event of it still on its
    /// way is not the next account's.
    var hasEnded: Bool { get }
    /// Asks for a fetch soon (a zone iCloud said was missing).
    func fetchSoon()
    func addPending(saves: [CKRecord.ID], deletes: [CKRecord.ID])
    func removePending(saves: [CKRecord.ID])
    func addPending(zoneSaves: [CKRecordZone.ID], zoneDeletes: [CKRecordZone.ID])
}

/// Every sync rule (docs/decisions.md, "iCloud sync"): which records go out and when, how
/// fetched records apply, conflicts, account changes. CloudKit's engine only moves records; this
/// actor decides. Never on the main thread.
public actor SyncCoordinator {
    private let main: AppDatabase
    private weak var host: (any SyncHost)?
    private weak var transport: (any SyncTransport)?
    private let device: SyncDeviceInfo
    /// This phone's device id outside the app (the Keychain); nil: none is kept.
    private let installID: (any SyncInstallIDStore)?
    private let now: @Sendable () -> Date
    private var deviceID: String?
    /// What each record carried when it was built for sending (or queued for deletion): the
    /// change's revision (acknowledged exactly, never a newer one), when it was written, and the
    /// value's fingerprint.
    private struct Sent: Equatable {
        var revision: Int64?
        var modifiedAt: Date?
        var hash: String?
    }
    private var inflight: [CKRecord.ID: Sent] = [:]
    /// A fetched change could not be written here: the engine's state is not saved for the rest
    /// of this launch, so the next launch fetches those changes again.
    public private(set) var mustRefetch = false
    /// Other devices fetched before the main database was started for the account, by record name:
    /// `initialize` stores them right after the account. In memory only, so a row on disk always
    /// has its account beside it. Nil: deleted since, so a save on its way is undone.
    private var earlyDevices: [String: OtherDevice?] = [:]
    /// Whether the engine's state may be saved now: everything fetched so far is on disk.
    public var savesEngineState: Bool { !mustRefetch && earlyDevices.isEmpty }
    /// Profile zones iCloud said were missing: after the next fetch, a profile still here gets its
    /// zone back; one deleted on another device (its record's deletion came in that fetch) does not.
    private var missingZones: Set<CKRecordZone.ID> = []
    private var lastDeviceSend: Date?
    /// The server time of this device's last saved Device record, used to keep the stored server
    /// time monotonic (`noteServerTime`).
    private var serverTime: Date?
    /// This device's record goes even if its tabs are what iCloud holds (a refresh).
    private var deviceRefreshDue = false
    /// In-memory twin of the purge marker, suppressing daily refresh, early-deletion resends and
    /// failed-save re-marks until a device save succeeds or sync stops.
    private var devicePurged = false
    /// In the fetch under way: the Plain zone, which holds every device's record, came in whole.
    /// Only then (and when no fetched change failed to store, `!mustRefetch`) does this device
    /// know the others well enough to prune stale local rows (`pruneOtherDevices`).
    private var plainZoneFetched = false
    private var deviceSendScheduled: Task<Void, Never>?
    private var pushScheduled: Task<Void, Never>?
    private var observers: [ProfileID: Task<Void, Never>] = [:]
    public private(set) var isRunning = false
    /// The account syncing now, and every account this device synced with before it.
    private var account: String?
    private var previouslySeen: Set<String> = []
    /// Databases started for `account` in this launch; only those send.
    private var initialized: Set<ProfileID> = []
    /// The starts under way (`initialize`): a second caller waits for the first, so a database
    /// never starts twice and forgets what came in between.
    private var initializing: [ProfileID: (account: String, task: Task<Int?, Never>)] = [:]
    /// Starts and stops, one after another: two starts never race on the Keychain and database, and
    /// a stop never reaches a database a later start has started.
    private var chain: Task<Void, Never>?
    /// Bumped by `stop()`; a start whose generation is stale after an await returns without
    /// changing state.
    private var stopGeneration: UInt64 = 0
    /// This phone's own earlier Device record names waiting to be deleted in iCloud.
    private var retiredDeviceIDs: Set<String> = []
    /// Device record names whose deletion arrived before this phone knew its own id, checked once
    /// `deviceID` is set so an early deletion of this phone's own record is sent again.
    private var earlyDeviceDeletions: Set<String> = []
    /// Wait between `applyRetrying` attempts; overridden in tests for deterministic timing.
    private var retryWait: @Sendable () async -> Void = { try? await Task.sleep(for: .milliseconds(200)) }

    /// Runs between what a write is decided by and the write; set in tests.
    private var beforeWrite: @Sendable () async -> Void = {}

    func setRetryWait(_ wait: @escaping @Sendable () async -> Void) {
        retryWait = wait
    }

    func setBeforeWrite(_ run: @escaping @Sendable () async -> Void) {
        beforeWrite = run
    }

    public init(
        main: AppDatabase, host: any SyncHost, device: SyncDeviceInfo, installID: (any SyncInstallIDStore)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.main = main
        self.host = host
        self.device = device
        self.installID = installID
        self.now = now
    }

    public func attach(_ transport: any SyncTransport) {
        self.transport = transport
    }

    // MARK: Starting and stopping

    /// Starts syncing for the account `account` (a fingerprint of its record id). The first time
    /// for an account, or for the one this device synced with before, existing data merges into
    /// iCloud; for a different account, only changes from now on go (this device's data is never
    /// copied into someone else's account).
    public func start(account: String) async {
        if chain == nil, isRunning, self.account == account { return }
        let generation = stopGeneration
        await inTurn { await self.runStart(account: account, generation: generation) }
    }

    /// Saves the engine's state, unless something fetched is not on disk (`savesEngineState`). A
    /// start or a stop that forgets the state meanwhile is not undone.
    func saveEngineState(_ data: Data, from source: any SyncTransport) async {
        guard savesEngineState, !source.hasEnded else { return }
        let generation = stopGeneration
        await beforeWrite()
        // Lost, the next launch starts from the older state and fetches again.
        do { try await main.setSyncState(CloudKitSync.engineStateKey, data) } catch { WriteFailures.note("sync.engineState", error) }
        guard !savesEngineState || generation != stopGeneration else { return }
        do { try await main.setSyncState(CloudKitSync.engineStateKey, nil) } catch { WriteFailures.note("sync.engineState", error) }
    }

    /// Starts for the account `lookup` finds; nil: none could be told. An answer that comes after a
    /// stop is dropped: whatever stopped sync asks again.
    public func start(lookup: @Sendable () async -> String?) async {
        let generation = stopGeneration
        guard let account = await lookup(), generation == stopGeneration else { return }
        await start(account: account)
    }

    /// Runs `work` once every start and stop before it is done.
    private func inTurn(_ work: @escaping @Sendable () async -> Void) async {
        let previous = chain
        let task = Task {
            await previous?.value
            await work()
        }
        chain = task
        await task.value
        if chain == task { chain = nil }
    }

    private func runStart(account: String, generation: UInt64) async {
        guard generation == stopGeneration else { return }
        if isRunning, self.account == account { return }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.syncInitialUpload, id: signposter.makeSignpostID())
        var marked = 0
        defer { signposter.endInterval(Signposts.syncInitialUpload, interval, "\(marked)") }
        // A read that fails is never taken for "no account before": sync waits for the next start.
        // Every account this device synced with before, written before any database starts: a
        // database that opens later decides by it. Seeded with the account the main database last
        // started with; this one counts from when the main database stores it.
        var seen: Set<String>
        let id: String
        let storedServerTime: Date?
        let retired: [String]
        let resetting: Bool
        do {
            // The id this phone kept wins, so a reinstall takes over its earlier record; the one
            // this install made goes to the Keychain for the next. A Keychain read failure ends
            // the start so nothing is replaced while the Keychain is unavailable.
            let kept = try installID?.read()
            let data = try await main.syncState(AppDatabase.syncAccountsSeenKey)
            guard generation == stopGeneration else { return }
            seen = Set(data.flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? [])
            let last = try await main.syncState(AppDatabase.syncAccountKey).flatMap { String(data: $0, encoding: .utf8) }
            guard generation == stopGeneration else { return }
            if let last { seen.insert(last) }
            resetting = last != account && (last != nil || main.isSyncTracking)
            // The main database starts first and stores its account then: with none stored, nothing
            // here synced with any account, also when an earlier start noted one and ended there.
            if last == nil, !main.isSyncTracking { seen = [] }
            // Rows of earlier launches only: this launch's wait in `earlyDevices`. The engine's
            // saved state may cover them, so it goes too and the next launch fetches again.
            if last != account, try await main.holdsOtherDevices() {
                guard generation == stopGeneration else { return }
                mustRefetch = true
                try await main.setSyncState(CloudKitSync.engineStateKey, nil)
                try await main.forgetOtherDevices()
            }
            guard generation == stopGeneration else { return }
            storedServerTime = try await main.syncServerTime()
            guard generation == stopGeneration else { return }
            try await main.setSyncState(
                AppDatabase.syncAccountsSeenKey, try JSONEncoder().encode(seen.sorted()))
            guard generation == stopGeneration else { return }
            id = try await main.syncDeviceID(kept: kept, keychainAvailable: installID != nil).id
            guard generation == stopGeneration else { return }
            if let installID, kept != id {
                do {
                    try installID.write(id)
                    do { try await main.markSyncDeviceIDBound() } catch { WriteFailures.note("sync.deviceIDBound", error) }
                    guard generation == stopGeneration else { return }
                } catch {
                    WriteFailures.note("sync.installID", error)
                }
            }
            retired = resetting ? [] : try await main.retiredDeviceIDs()
            guard generation == stopGeneration else { return }
        } catch {
            return
        }
        deviceID = id
        serverTime = resetting ? nil : storedServerTime
        retiredDeviceIDs = Set(retired)
        if resetting { devicePurged = false }
        // Reconcile any Device fetches or deletions that arrived before this phone knew its own id.
        let earlyDeletions = earlyDeviceDeletions
        earlyDeviceDeletions = []
        for name in [id] + retired {
            await applyRetrying(generation: generation) { try await self.main.removeOtherDevice(id: name) }
            guard generation == stopGeneration else { return }
        }
        var ownDeviceDeleted = false
        if !devicePurged, earlyDeletions.contains(id) {
            if await applyRetryingResult(generation: generation, { try await self.main.resendOwnDevice(recordName: id, at: self.now()) }) == true {
                ownDeviceDeleted = true
            }
            guard generation == stopGeneration else { return }
        }
        if !retired.isEmpty {
            let ids = retired.map { CKRecord.ID(recordName: $0, zoneID: SyncZone.plain) }
            transport?.removePending(saves: ids)
            transport?.addPending(saves: [], deletes: ids)
        }
        self.account = account
        previouslySeen = seen
        initialized = []
        isRunning = true
        main.releaseOtherDevices()
        transport?.addPending(zoneSaves: [SyncZone.plain, SyncZone.profile(Profile.defaultID)], zoneDeletes: [])
        // The main database first: without it (the profile list, other devices' tabs) nothing syncs.
        guard let mainMarked = await initialize(main, profile: Profile.defaultID) else {
            if generation == stopGeneration { isRunning = false }
            return
        }
        guard generation == stopGeneration else { return }
        marked += mainMarked
        for (profile, database) in await databases() where profile != Profile.defaultID {
            guard generation == stopGeneration else { return }
            marked += await initialize(database, profile: profile) ?? 0
            guard generation == stopGeneration else { return }
        }
        // History deletes and page records past their time.
        for (profile, database) in await databases() where initialized.contains(profile) {
            guard generation == stopGeneration else { return }
            guard let names = try? await database.expireSyncHistory(now: now()) else { continue }
            guard generation == stopGeneration else { return }
            transport?.addPending(saves: [], deletes: names.map { CKRecord.ID(recordName: $0, zoneID: SyncZone.profile(profile)) })
        }
        guard generation == stopGeneration else { return }
        await host?.syncRunning(true)
        guard generation == stopGeneration else { return }
        await refreshDeviceIfDue()
        guard generation == stopGeneration else { return }
        await pushOutbox(deviceNow: ownDeviceDeleted)
    }

    /// Starts `database` for the current account, once per launch; nil when it can't be told or
    /// written (it then sends nothing, and is tried again on the next push). Each database records
    /// the account it started with, in the transaction that sets its exclusions, so one that opens
    /// late (a profile's, even launches later) decides on its own: it takes part with its existing
    /// data only for the account it synced with before, or, never synced, when this device has
    /// known no other account. Its zone is saved then (never again: a profile zone that
    /// disappears was deleted on another device). Returns how many things it marked.
    private func initialize(_ database: AppDatabase, profile: ProfileID) async -> Int? {
        guard let account else { return nil }
        if initialized.contains(profile) { return 0 }
        if let running = initializing[profile], running.account == account {
            return await running.task.value == nil ? nil : 0
        }
        let generation = stopGeneration
        let task = Task { await runInitialize(database, profile: profile, account: account, generation: generation) }
        initializing[profile] = (account, task)
        let marked = await task.value
        if initializing[profile]?.task == task { initializing[profile] = nil }
        return marked
    }

    private func runInitialize(_ database: AppDatabase, profile: ProfileID, account: String, generation: UInt64) async -> Int? {
        guard generation == stopGeneration, self.account == account else { return nil }
        let started: String?
        do {
            started = try await database.syncState(AppDatabase.syncAccountKey).flatMap { String(data: $0, encoding: .utf8) }
        } catch {
            return nil
        }
        guard generation == stopGeneration, self.account == account else { return nil }
        var marked = 0
        if started != account || !database.isSyncTracking {
            let marking = started == account || (started == nil && previouslySeen.isSubset(of: [account]))
            do {
                marked = try await database.startSyncTracking(
                    account: account, markingExisting: marking, resetting: started != account && (started != nil || database.isSyncTracking), now: now())
            } catch {
                return nil
            }
            guard generation == stopGeneration, self.account == account else { return nil }
            transport?.addPending(zoneSaves: [SyncZone.profile(profile)], zoneDeletes: [])
        }
        var devicesStored = false
        if profile == Profile.defaultID {
            devicesStored = await storeEarlyDevices(account: account)
            guard generation == stopGeneration, self.account == account else { return nil }
        }
        // No wait between the last look at `earlyDevices` and this: from here on they are stored
        // as they come.
        initialized.insert(profile)
        if observers[profile] == nil {
            observers[profile] = Task { [weak self] in
                for await _ in database.syncOutboxChanges() {
                    await self?.schedulePush()
                }
            }
        }
        if devicesStored { await host?.otherDevicesChanged() }
        return marked
    }

    /// Stores the devices fetched before the main database was started. Not stored, they are
    /// fetched again next launch (`mustRefetch`). Returns whether any was stored.
    private func storeEarlyDevices(account: String) async -> Bool {
        let generation = stopGeneration
        var stored = false
        while !earlyDevices.isEmpty {
            // Read again at each try: one deleted since the last is not written back.
            let saved = await applyRetryingResult(generation: generation) {
                let devices = await self.earlyDevices
                await self.beforeWrite()
                try await self.main.saveOtherDevices(devices.values.compactMap { $0 }, account: account)
                for (name, device) in devices where device == nil { try await self.main.removeOtherDevice(id: name) }
                return devices
            }
            guard isSameRun(generation: generation) else { return stored }
            guard let saved else {
                earlyDevices = [:]
                return stored
            }
            // One fetched again or deleted meanwhile goes in the next round.
            for (name, device) in saved where earlyDevices[name] == .some(device) { earlyDevices.removeValue(forKey: name) }
            stored = true
        }
        return stored
    }

    /// The account signed out or changed: sync stops, and everything it kept goes (record names,
    /// other devices' tabs). Favorites, history and the reading list stay: they are the user's.
    public func stop() async {
        main.holdOtherDevices()
        stopGeneration &+= 1
        isRunning = false
        account = nil
        initialized = []
        initializing = [:]
        for task in observers.values { task.cancel() }
        observers = [:]
        pushScheduled?.cancel()
        deviceSendScheduled?.cancel()
        inflight = [:]
        lastDeviceSend = nil
        serverTime = nil
        deviceRefreshDue = false
        devicePurged = false
        plainZoneFetched = false
        retiredDeviceIDs = []
        earlyDeviceDeletions = []
        earlyDevices = [:]
        await inTurn { await self.runStop() }
    }

    private func runStop() async {
        for (_, database) in await databases() {
            do { try await database.stopSyncTracking() } catch { WriteFailures.note("sync.stopTracking", error) }
        }
        await host?.otherDevicesChanged()
        await host?.syncRunning(false)
    }

    /// Main first (Personal), then every other profile's database that opens.
    private func databases() async -> [(ProfileID, AppDatabase)] {
        var result: [(ProfileID, AppDatabase)] = [(Profile.defaultID, main)]
        guard let host else { return result }
        for id in await host.profileIDs() where id != Profile.defaultID {
            if let database = await host.database(for: id) { result.append((id, database)) }
        }
        return result
    }

    /// The database a fetched change goes to, only once it is started for the current account (a
    /// change from this account must never reach data kept from another).
    private func startedDatabase(for zone: CKRecordZone.ID) async -> (ProfileID, AppDatabase)? {
        guard let (profile, database) = await database(for: zone),
              await initialize(database, profile: profile) != nil
        else { return nil }
        return (profile, database)
    }

    private func database(for zone: CKRecordZone.ID) async -> (ProfileID, AppDatabase)? {
        if zone == SyncZone.plain { return (Profile.defaultID, main) }
        guard let profile = SyncZone.profileID(of: zone) else { return nil }
        if profile == Profile.defaultID { return (profile, main) }
        guard let database = await host?.database(for: profile) else { return nil }
        return (profile, database)
    }

    // MARK: Sending

    private func schedulePush() {
        guard isRunning, pushScheduled == nil else { return }
        pushScheduled = Task { [weak self] in
            // Coalesces a burst of writes (a page load writes a visit, then its title).
            try? await Task.sleep(for: .seconds(2))
            await self?.runScheduledPush()
        }
    }

    private func runScheduledPush() async {
        pushScheduled = nil
        await pushOutbox()
    }

    /// Hands every database's outbox to the engine: a save for each thing that holds a value, a
    /// delete for each that is gone. This device's tabs go at most every
    /// `FixedChoices.deviceTabsPublishInterval` unless `deviceNow`.
    public func pushOutbox(deviceNow: Bool = false) async {
        guard isRunning, let transport else { return }
        let generation = stopGeneration
        for (profile, database) in await databases() {
            // Only a database started for this account sends.
            guard await initialize(database, profile: profile) != nil else { continue }
            guard let changes = try? await database.syncOutbox() else { continue }
            var ready: [SyncChange] = []
            ready.reserveCapacity(changes.count)
            for change in changes {
                if change.entity.kind == .device, !deviceNow, !deviceIsDue() {
                    scheduleDeviceSend()
                    continue
                }
                ready.append(change)
            }
            var saves: [CKRecord.ID] = []
            var deletes: [CKRecord.ID] = []
            var zoneDeletes: [CKRecordZone.ID] = []
            if !ready.isEmpty {
                // One read transaction for all outbox items of this database; if the batch read
                // itself throws, fall back to per-item reads so one failure never stalls the rest.
                let snapshots: [SyncOutboxSnapshot]
                if let batched = try? await database.syncOutboxSnapshots(for: ready, now: now()) {
                    snapshots = batched
                } else {
                    var fallback: [SyncOutboxSnapshot] = []
                    fallback.reserveCapacity(ready.count)
                    for change in ready {
                        // A read that failed is not a missing mapping or a deletion: it waits for the next push.
                        do {
                            let known = try await database.syncRecordName(for: change.entity, creating: false)
                            let snapshot = try await database.syncSnapshot(for: change.entity, recordName: known, now: now())
                            fallback.append(SyncOutboxSnapshot(
                                change: change, recordName: known, value: snapshot.value,
                                systemFields: snapshot.systemFields, lastHash: snapshot.lastHash))
                        } catch {
                            continue
                        }
                    }
                    snapshots = fallback
                }
                var toMarkSent: [(entity: SyncEntity, revision: Int64)] = []
                var toCreate: [(entity: SyncEntity, proposed: String?, zone: CKRecordZone.ID)] = []
                var loserWinners: [(winner: String, zone: CKRecordZone.ID)] = []
                for snapshot in snapshots {
                    let change = snapshot.change
                    let entity = change.entity
                    let zone = SyncZone.zone(for: entity.kind, profile: profile)
                    let known = snapshot.recordName
                    let payload: SyncPayload
                    switch snapshot.value {
                    case .excluded:
                        // Never sent to this account, and never deleted there either.
                        toMarkSent.append((entity, change.revision))
                        continue
                    case .gone:
                        if let known {
                            let id = CKRecord.ID(recordName: known, zoneID: zone)
                            if inflight[id] == nil { inflight[id] = Sent(revision: change.revision) }
                            deletes.append(id)
                            if entity.kind == .profile, let gone = UUID(uuidString: entity.key), gone != Profile.defaultID {
                                zoneDeletes.append(SyncZone.profile(gone))
                            }
                        } else {
                            toMarkSent.append((entity, change.revision))
                        }
                        continue
                    case .value(let value):
                        payload = value
                    }
                    if let name = known {
                        let id = CKRecord.ID(recordName: name, zoneID: zone)
                        // The same value as last sent or applied: nothing to send (an echo of a fetched change).
                        // Not while a send of another value (or a delete) is on its way: that one
                        // lands after, so this change still goes (an edit undone mid-send).
                        let landing = inflight[id].map { $0.hash != payload.fingerprint } ?? false
                        if snapshot.lastHash == payload.fingerprint, snapshot.systemFields != nil, !landing,
                           !(entity.kind == .device && deviceRefreshDue) {
                            toMarkSent.append((entity, change.revision))
                            loserWinners.append((name, zone))
                            continue
                        }
                        saves.append(id)
                    } else {
                        let proposed: String? = switch entity.kind {
                        case .device: deviceID
                        case .profile, .historyClear: entity.key
                        default: nil
                        }
                        toCreate.append((entity, proposed, zone))
                    }
                }
                await beforeWrite()
                // Read for an account that is gone: nothing of it goes to the next one.
                guard generation == stopGeneration else { return }
                if !toMarkSent.isEmpty || !toCreate.isEmpty || !loserWinners.isEmpty {
                    do {
                        let (createdNames, losersByWinner) = try await database.commitSyncPush(
                            markSent: toMarkSent,
                            createRecordNames: toCreate.map { ($0.entity, $0.proposed) },
                            takeLosersFor: loserWinners.map(\.winner)
                        )
                        for item in toCreate {
                            if let name = createdNames[item.entity] {
                                saves.append(CKRecord.ID(recordName: name, zoneID: item.zone))
                            }
                        }
                        for (winner, zone) in loserWinners {
                            if let losers = losersByWinner[winner] {
                                deletes += losers.map { CKRecord.ID(recordName: $0, zoneID: zone) }
                            }
                        }
                    } catch {
                        WriteFailures.note("sync.pushOutbox", error)
                    }
                }
            }
            guard generation == stopGeneration else { return }
            transport.addPending(saves: saves, deletes: deletes)
            if !zoneDeletes.isEmpty { transport.addPending(zoneSaves: [], zoneDeletes: zoneDeletes) }
        }
    }

    /// This device's record goes again once `FixedChoices.otherDeviceRefreshInterval` has passed
    /// since it last reached iCloud, even with no tab changed: a device in use never ages out on
    /// the others. A `sentAt` in the future (saved while the clock was ahead and later set back)
    /// counts as due so refresh is never suppressed. The purge marker is checked first, regardless
    /// of `sentAt` (and read errors skip rather than force a refresh), so after any purge nothing
    /// goes until a tab change sends this device's record again.
    private func refreshDeviceIfDue() async {
        guard isRunning, !devicePurged else { return }
        let purged: Bool
        do { purged = try await main.syncState(AppDatabase.syncDevicePurgedKey) != nil } catch { return }
        guard isRunning, !devicePurged, !purged else { return }
        let sentAt: Date?
        do { sentAt = try await main.syncDeviceSentAt() } catch { return }
        guard isRunning, !devicePurged else { return }
        let current = now()
        if let sentAt, sentAt <= current, current.timeIntervalSince(sentAt) < FixedChoices.otherDeviceRefreshInterval { return }
        deviceRefreshDue = true
        do { try await main.markForSync(SyncEntity(.device, ""), at: current) } catch { WriteFailures.note("sync.markForSync", error) }
    }

    /// Records the server time of this device's last saved Device record, so a fast local clock
    /// cannot hide or prune other devices early. Internal so tests can supply a server time when
    /// fake `CKRecord`s carry no `modificationDate`.
    func noteServerTime(_ date: Date) async {
        if let current = serverTime, current >= date { return }
        serverTime = date
        do { try await main.recordSyncServerTime(date) } catch { WriteFailures.note("sync.serverTime", error) }
    }

    /// Removes local `syncDevice` rows past `FixedChoices.otherDeviceLifetime` so dead entries
    /// stop taking space here. Local only: no phone ever deletes another phone's Device record
    /// from iCloud. Runs only right after a fetch of the Plain zone, when what this device knows
    /// of the others is current.
    private func pruneOtherDevices() async {
        guard isRunning else { return }
        let generation = stopGeneration
        let pruned: Int
        do {
            pruned = try await main.pruneOtherDevices(now: now())
        } catch {
            WriteFailures.note("sync.pruneOtherDevices", error)
            return
        }
        guard isRunning, generation == stopGeneration, pruned > 0 else { return }
        await host?.otherDevicesChanged()
    }

    private func deviceIsDue() -> Bool {
        guard let lastDeviceSend else { return true }
        return now().timeIntervalSince(lastDeviceSend) >= FixedChoices.deviceTabsPublishInterval
    }

    private func scheduleDeviceSend() {
        guard deviceSendScheduled == nil else { return }
        let wait = max(1, FixedChoices.deviceTabsPublishInterval - (lastDeviceSend.map { now().timeIntervalSince($0) } ?? 0))
        deviceSendScheduled = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            await self?.runDeviceSend()
        }
    }

    private func runDeviceSend() async {
        deviceSendScheduled = nil
        await pushOutbox(deviceNow: true)
    }

    /// The record to send for `id`, built from what the database holds now; nil when there is
    /// nothing to send (it became a delete, or it is unknown here).
    public func record(for id: CKRecord.ID) async -> CKRecord? {
        guard let (_, database) = await database(for: id.zoneID),
              let entity = try? await database.syncEntity(forRecordName: id.recordName)
        else {
            transport?.removePending(saves: [id])
            return nil
        }
        // The value, its change and the server's fields from one read: the send acknowledges
        // exactly the change it carries.
        guard let snapshot = try? await database.syncSnapshot(for: entity, recordName: id.recordName, now: now()) else { return nil }
        if snapshot.devicePurgeHeld {
            transport?.removePending(saves: [id])
            return nil
        }
        let payload: SyncPayload
        switch snapshot.value {
        case .value(let value): payload = value
        case .excluded:
            transport?.removePending(saves: [id])
            return nil
        case .gone:
            transport?.removePending(saves: [id])
            transport?.addPending(saves: [], deletes: [id])
            return nil
        }
        // This device's tabs carry when they were sent: other devices age them out by it.
        let modifiedAt = entity.kind == .device ? now() : (snapshot.pending?.changedAt ?? now())
        inflight[id] = Sent(revision: snapshot.pending?.revision, modifiedAt: modifiedAt, hash: payload.fingerprint)
        return SyncRecordCodec.record(
            for: payload, id: id, type: SyncRecordCodec.recordType(of: entity.kind), modifiedAt: modifiedAt,
            systemFields: snapshot.systemFields, device: device)
    }

    /// The engine's report of a send.
    public func sent(
        saved: [CKRecord], failedSaves: [(CKRecord, CKError)], deleted: [CKRecord.ID], failedDeletes: [(CKRecord.ID, CKError)]
    ) async {
        var zoneCache: [CKRecordZone.ID: (ProfileID, AppDatabase)?] = [:]
        if !saved.isEmpty {
            struct SavedGroup {
                let database: AppDatabase
                var items: [(record: SyncSavedRecord, zoneID: CKRecordZone.ID, modificationDate: Date?)]
            }
            var groups: [SavedGroup] = []
            var groupIndex: [ObjectIdentifier: Int] = [:]
            // Each record stays in flight until its acknowledgment is stored: a push meanwhile
            // must not take the old `lastHash` for what iCloud holds.
            var acknowledged: [(CKRecord.ID, Sent?)] = []
            for record in saved {
                let id = record.recordID
                guard let database = await resolveDatabase(for: id.zoneID, cache: &zoneCache) else {
                    inflight[id] = nil
                    continue
                }
                let sent = inflight[id]
                acknowledged.append((id, sent))
                let savedRecord = SyncSavedRecord(
                    recordName: id.recordName,
                    systemFields: SyncRecordCodec.encodeSystemFields(record),
                    hash: sent?.hash,
                    modifiedAt: sent?.modifiedAt,
                    revision: sent?.revision
                )
                let key = ObjectIdentifier(database)
                if let index = groupIndex[key] {
                    groups[index].items.append((savedRecord, id.zoneID, record.modificationDate))
                } else {
                    groupIndex[key] = groups.count
                    groups.append(SavedGroup(database: database, items: [(savedRecord, id.zoneID, record.modificationDate)]))
                }
            }
            for group in groups {
                do {
                    let result = try await group.database.recordSyncSaves(group.items.map(\.record))
                    // Changed again while on its way: the engine may have dropped the save queued
                    // meanwhile with the one it just finished, so the change goes on its own push.
                    if result.changedSince { schedulePush() }
                    if !result.losers.isEmpty {
                        var loserIDs: [CKRecord.ID] = []
                        for item in group.items {
                            if let losers = result.losers[item.record.recordName] {
                                loserIDs += losers.map { CKRecord.ID(recordName: $0, zoneID: item.zoneID) }
                            }
                        }
                        if !loserIDs.isEmpty {
                            transport?.addPending(saves: [], deletes: loserIDs)
                        }
                    }
                    if !result.savedDeviceRecordNames.isEmpty {
                        let deviceNames = Set(result.savedDeviceRecordNames)
                        lastDeviceSend = now()
                        deviceRefreshDue = false
                        devicePurged = false
                        for item in group.items where deviceNames.contains(item.record.recordName) {
                            if let modified = item.modificationDate { await noteServerTime(modified) }
                        }
                    }
                } catch {
                    WriteFailures.note("sync.markSent", error)
                }
            }
            landed(acknowledged)
        }
        if !deleted.isEmpty {
            await forgetDeletedBatch(deleted, zoneCache: &zoneCache)
        }
        for (record, error) in failedSaves {
            await failedSave(record, error)
        }
        let missingDeletes = failedDeletes.compactMap { id, error in
            (error.code == .unknownItem || error.code == .zoneNotFound) ? id : nil
        }
        if !missingDeletes.isEmpty {
            await forgetDeletedBatch(missingDeletes, zoneCache: &zoneCache)
        }
    }

    /// Acknowledged sends leave `inflight`, unless a newer send of the record replaced them.
    private func landed(_ acknowledged: [(CKRecord.ID, Sent?)]) {
        for (id, sent) in acknowledged where inflight[id] == sent { inflight[id] = nil }
    }

    private func resolveDatabase(
        for zone: CKRecordZone.ID, cache: inout [CKRecordZone.ID: (ProfileID, AppDatabase)?]
    ) async -> AppDatabase? {
        if let cached = cache[zone] { return cached?.1 }
        let resolved = await database(for: zone)
        cache[zone] = .some(resolved)
        return resolved?.1
    }

    private func forgetDeletedBatch(
        _ ids: [CKRecord.ID], zoneCache: inout [CKRecordZone.ID: (ProfileID, AppDatabase)?]
    ) async {
        struct DeletedGroup {
            let database: AppDatabase
            var items: [SyncDeletedRecord]
            var plainNames: [String]
        }
        var groups: [DeletedGroup] = []
        var groupIndex: [ObjectIdentifier: Int] = [:]
        var acknowledged: [(CKRecord.ID, Sent?)] = []
        defer { landed(acknowledged) }
        for id in ids {
            guard let database = await resolveDatabase(for: id.zoneID, cache: &zoneCache) else {
                inflight[id] = nil
                continue
            }
            let sent = inflight[id]
            acknowledged.append((id, sent))
            let isPlain = id.zoneID == SyncZone.plain
            let item = SyncDeletedRecord(recordName: id.recordName, revision: sent?.revision, isPlainZone: isPlain)
            let key = ObjectIdentifier(database)
            if let index = groupIndex[key] {
                groups[index].items.append(item)
                if isPlain { groups[index].plainNames.append(id.recordName) }
            } else {
                groupIndex[key] = groups.count
                groups.append(DeletedGroup(
                    database: database, items: [item], plainNames: isPlain ? [id.recordName] : []))
            }
        }
        for group in groups {
            do {
                // Added back while the delete was on its way: it goes again as a new record.
                if try await group.database.forgetSyncDeleted(group.items) { schedulePush() }
                if !group.plainNames.isEmpty {
                    retiredDeviceIDs.subtract(group.plainNames)
                }
            } catch {
                WriteFailures.note("sync.forgetRecord", error)
            }
        }
    }

    private func failedSave(_ record: CKRecord, _ error: CKError) async {
        let id = record.recordID
        // Refused, it is no longer on its way (a retry builds it again, `record(for:)`).
        let sent = inflight.removeValue(forKey: id)
        switch error.code {
        case .serverRecordChanged:
            if let server = error.serverRecord, server.recordType == SyncRecordType.device {
                // This device's own record, which only it writes: an earlier install on this
                // phone saved it (a reinstall takes it over). Ours replaces it, on its change tag,
                // only once the server's fields are stored (otherwise the outbox entry stays for
                // the next push).
                if let (_, database) = await database(for: id.zoneID) {
                    do {
                        _ = try await database.saveSyncSystemFields(SyncRecordCodec.encodeSystemFields(server), recordName: id.recordName)
                        transport?.addPending(saves: [id], deletes: [])
                    } catch { WriteFailures.note("sync.systemFields", error) }
                }
            } else {
                if let server = error.serverRecord {
                    // Another device saved it first: merge its value by the rules, then ours goes
                    // again on its change tag.
                    await fetched(modifications: [server], deletions: [])
                }
                transport?.addPending(saves: [id], deletes: [])
            }
        case .zoneNotFound, .userDeletedZone:
            if let profile = SyncZone.profileID(of: id.zoneID), profile != Profile.defaultID {
                // Deleted with its profile on another device, or lost (a reset): the next fetch
                // tells which. Nothing here is deleted for it; only the profile's record does that.
                missingZones.insert(id.zoneID)
                transport?.fetchSoon()
            } else {
                transport?.addPending(zoneSaves: [id.zoneID], zoneDeletes: [])
                if let (_, database) = await database(for: id.zoneID) {
                    await markEverything(database, zone: id.zoneID)
                }
                await pushOutbox()
            }
        case .unknownItem:
            // Our copy names a record iCloud no longer has: save it as a new one.
            guard let (_, database) = await database(for: id.zoneID),
                  let entity = try? await database.syncEntity(forRecordName: id.recordName)
            else { return }
            transport?.removePending(saves: [id])
            do { try await database.forgetSyncRecord(id.recordName) } catch { WriteFailures.note("sync.forgetRecord", error) }
            if !(entity.kind == .device && devicePurged) {
                do { try await database.markForSync(entity, at: now()) } catch { WriteFailures.note("sync.markForSync", error) }
            }
            await pushOutbox()
        case .quotaExceeded:
            await host?.iCloudFull()
        case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable, .requestRateLimited,
             .notAuthenticated, .operationCancelled, .accountTemporarilyUnavailable:
            break // The engine tries again on its own.
        case .batchRequestFailed:
            transport?.addPending(saves: [id], deletes: [])
        default:
            // Refused for good (too large, invalid): dropped, so it never blocks the rest.
            guard let (_, database) = await database(for: id.zoneID),
                  let entity = try? await database.syncEntity(forRecordName: id.recordName)
            else { return }
            // Only the change this request carried; a newer one (a fix) still goes.
            if let revision = sent?.revision {
                do { try await database.markSyncSent(entity, revision: revision) } catch { WriteFailures.note("sync.markSent", error) }
            }
        }
    }

    // MARK: Fetching

    /// Records fetched from iCloud: profiles first (so a profile's data finds its profile),
    /// changes before deletions (a merged record's deletion then finds nothing to remove).
    /// `source`: the engine that fetched them; nothing from one that ended is taken.
    public func fetched(
        modifications: [CKRecord], deletions: [(CKRecord.ID, String)], from source: (any SyncTransport)? = nil
    ) async {
        if let source, source.hasEnded { return }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.syncApply, id: signposter.makeSignpostID())
        defer { signposter.endInterval(Signposts.syncApply, interval, "\(modifications.count + deletions.count)") }
        let fetchGeneration = stopGeneration
        var profiles: [RemoteProfile] = []
        var devicesChanged = false
        var ownDeviceDeleted = false
        var startedZones: [CKRecordZone.ID: AppDatabase] = [:]
        var unavailableZones: Set<CKRecordZone.ID> = []

        struct ModificationBatch {
            let database: AppDatabase
            var nonHistory: [SyncIncomingRecord] = []
            var history: [SyncIncomingRecord] = []
        }
        var otherDevices: [OtherDevice] = []
        var retiredDeletes: [CKRecord.ID] = []
        var modBatches: [ModificationBatch] = []
        var modBatchIndex: [ObjectIdentifier: Int] = [:]

        var profileBatches: [ModificationBatch] = []
        var profileBatchIndex: [ObjectIdentifier: Int] = [:]
        var otherRecords: [CKRecord] = []
        otherRecords.reserveCapacity(modifications.count)
        for record in modifications {
            if record.recordType == SyncRecordType.profile {
                if !isSameRun(generation: fetchGeneration) { return }
                guard let decoded = SyncRecordCodec.decode(record),
                      case .payload(let payload, let modifiedAt) = decoded
                else { continue }
                guard let database = await resolveStartedDatabase(
                    for: record.recordID.zoneID, generation: fetchGeneration,
                    started: &startedZones, unavailable: &unavailableZones)
                else { continue }
                if !isSameRun(generation: fetchGeneration) { return }
                let incoming = SyncIncomingRecord(
                    recordName: record.recordID.recordName, payload: payload, modifiedAt: modifiedAt,
                    systemFields: SyncRecordCodec.encodeSystemFields(record))
                let key = ObjectIdentifier(database)
                if let existing = profileBatchIndex[key] {
                    profileBatches[existing].nonHistory.append(incoming)
                } else {
                    profileBatchIndex[key] = profileBatches.count
                    profileBatches.append(ModificationBatch(database: database, nonHistory: [incoming]))
                }
            } else {
                otherRecords.append(record)
            }
        }
        // Apply winning profiles to the database and host BEFORE resolving any dependent
        // profile-zone databases, so a new profile's data and deletions arriving in the same
        // fetch batch find the installed profile and never poison `unavailableZones`.
        for batch in profileBatches where !batch.nonHistory.isEmpty {
            if !isSameRun(generation: fetchGeneration) { return }
            let database = batch.database
            let records = batch.nonHistory
            if let applied = await applyRetryingResult(generation: fetchGeneration, {
                try await database.applySyncRecords(records, now: self.now())
            }) {
                profiles += applied.map { RemoteProfile(id: $0.id, name: $0.name, position: $0.position) }
            }
        }
        if !isSameRun(generation: fetchGeneration) { return }
        if !profiles.isEmpty {
            if await host?.applyRemoteProfiles(profiles) == false {
                if isSameRun(generation: fetchGeneration) { mustRefetch = true }
            }
            for profile in profiles {
                unavailableZones.remove(SyncZone.profile(profile.id))
            }
        }

        for record in otherRecords {
            if !isSameRun(generation: fetchGeneration) { return }
            guard let decoded = SyncRecordCodec.decode(record) else { continue }
            switch decoded {
            case .device(let other):
                guard other.id != deviceID else { continue }
                if retiredDeviceIDs.contains(other.id) {
                    // This phone's own earlier record, waiting to be deleted in iCloud: ignore it
                    // and keep its delete queued.
                    retiredDeletes.append(record.recordID)
                    continue
                }
                otherDevices.append(other)
            case .payload(let payload, let modifiedAt):
                guard let database = await resolveStartedDatabase(
                    for: record.recordID.zoneID, generation: fetchGeneration,
                    started: &startedZones, unavailable: &unavailableZones)
                else { continue }
                if !isSameRun(generation: fetchGeneration) { return }
                let incoming = SyncIncomingRecord(
                    recordName: record.recordID.recordName, payload: payload, modifiedAt: modifiedAt,
                    systemFields: SyncRecordCodec.encodeSystemFields(record))
                let key = ObjectIdentifier(database)
                let index: Int
                if let existing = modBatchIndex[key] {
                    index = existing
                } else {
                    index = modBatches.count
                    modBatchIndex[key] = index
                    modBatches.append(ModificationBatch(database: database))
                }
                switch payload {
                case .historyPage, .historyClear:
                    modBatches[index].history.append(incoming)
                default:
                    modBatches[index].nonHistory.append(incoming)
                }
            }
        }
        if !isSameRun(generation: fetchGeneration) { return }
        if !retiredDeletes.isEmpty {
            transport?.addPending(saves: [], deletes: retiredDeletes)
        }
        if !initialized.contains(Profile.defaultID) {
            for device in otherDevices { earlyDevices[device.id] = device }
        } else if !otherDevices.isEmpty {
            let devices = otherDevices, account = account
            if await applyRetrying(generation: fetchGeneration, { try await self.main.saveOtherDevices(devices, account: account) }) {
                devicesChanged = true
            }
        }
        for batch in modBatches {
            let database = batch.database
            if !batch.nonHistory.isEmpty {
                if !isSameRun(generation: fetchGeneration) { return }
                let records = batch.nonHistory
                await applyRetrying(generation: fetchGeneration) {
                    _ = try await database.applySyncRecords(records, now: self.now())
                }
            }
            if !batch.history.isEmpty {
                if !isSameRun(generation: fetchGeneration) { return }
                let records = batch.history
                await applyRetrying(generation: fetchGeneration) {
                    try await database.applySyncHistoryRecords(records, now: self.now())
                }
            }
        }
        if !isSameRun(generation: fetchGeneration) { return }

        struct DeletionBatch {
            let database: AppDatabase
            var recordNames: [String] = []
        }
        var delBatches: [DeletionBatch] = []
        var delBatchIndex: [ObjectIdentifier: Int] = [:]

        for (id, type) in deletions {
            if !isSameRun(generation: fetchGeneration) { return }
            switch type {
            case SyncRecordType.device where id.recordName == deviceID:
                // This device's own record was deleted in iCloud (for example by an earlier build
                // whose view was stale): forget its fields and send it again as a new record.
                let recordName = id.recordName
                if await applyRetryingResult(generation: fetchGeneration, { try await self.main.resendOwnDevice(recordName: recordName, at: self.now()) }) == true {
                    ownDeviceDeleted = true
                }
            case SyncRecordType.device:
                if deviceID == nil { earlyDeviceDeletions.insert(id.recordName) }
                if earlyDevices[id.recordName] != nil { earlyDevices.updateValue(nil, forKey: id.recordName) }
                let recordName = id.recordName
                if let own = await applyRetryingResult(generation: fetchGeneration, {
                    try await self.main.removeFetchedDevice(id: recordName, at: self.now())
                }) {
                    if own {
                        ownDeviceDeleted = true
                    } else {
                        devicesChanged = true
                    }
                }
            case SyncRecordType.profile:
                // Only a profile this account knows (its record was sent or fetched here since the
                // account started): never one kept from another account.
                let known: SyncEntity?
                do { known = try await main.syncEntity(forRecordName: id.recordName) } catch {
                    if isSameRun(generation: fetchGeneration) { mustRefetch = true }
                    continue
                }
                if !isSameRun(generation: fetchGeneration) { return }
                guard known != nil else { continue }
                // The record's name is forgotten only once the profile is gone here, so a deletion
                // that failed is fetched and done again.
                if let profile = UUID(uuidString: id.recordName), profile != Profile.defaultID {
                    if await host?.deleteRemoteProfile(profile) == false {
                        if isSameRun(generation: fetchGeneration) { mustRefetch = true }
                        continue
                    }
                    if let deletedDB = startedZones.removeValue(forKey: SyncZone.profile(profile)),
                       let index = delBatchIndex[ObjectIdentifier(deletedDB)] {
                        delBatches[index].recordNames.removeAll()
                    }
                }
                await applyRetrying(generation: fetchGeneration) { try await self.main.applySyncDeletion(recordName: id.recordName) }
            default:
                guard let database = await resolveStartedDatabase(
                    for: id.zoneID, generation: fetchGeneration,
                    started: &startedZones, unavailable: &unavailableZones)
                else { continue }
                let key = ObjectIdentifier(database)
                if let existing = delBatchIndex[key] {
                    delBatches[existing].recordNames.append(id.recordName)
                } else {
                    delBatchIndex[key] = delBatches.count
                    delBatches.append(DeletionBatch(database: database, recordNames: [id.recordName]))
                }
            }
        }
        for batch in delBatches where !batch.recordNames.isEmpty {
            if !isSameRun(generation: fetchGeneration) { return }
            let database = batch.database
            let names = batch.recordNames
            await applyRetrying(generation: fetchGeneration) {
                try await database.applySyncDeletions(recordNames: names)
            }
        }
        if !isSameRun(generation: fetchGeneration) { return }
        if devicesChanged { await host?.otherDevicesChanged() }
        if ownDeviceDeleted { await pushOutbox(deviceNow: true) }
    }

    private func resolveStartedDatabase(
        for zone: CKRecordZone.ID, generation: UInt64,
        started: inout [CKRecordZone.ID: AppDatabase], unavailable unavailableZones: inout Set<CKRecordZone.ID>
    ) async -> AppDatabase? {
        if let cached = started[zone] { return cached }
        if unavailableZones.contains(zone) { return nil }
        guard let (_, database) = await startedDatabase(for: zone) else {
            unavailableZones.insert(zone)
            if isSameRun(generation: generation) {
                await unavailable(zone)
            }
            return nil
        }
        started[zone] = database
        return database
    }

    private func isSameRun(generation: UInt64) -> Bool {
        stopGeneration == generation
    }

    /// Writes a fetched change, trying twice more; when it still fails, the engine's state stops
    /// being saved (`mustRefetch`), so the change is fetched again next launch, never skipped.
    /// Returns `false` without writing or setting `mustRefetch` once `stop()` ran, since the fetch
    /// belonged to a stopped account.
    @discardableResult
    private func applyRetrying(
        generation: UInt64? = nil, _ write: @Sendable () async throws -> Void
    ) async -> Bool {
        await applyRetryingResult(generation: generation) {
            try await write()
            return true
        } ?? false
    }

    /// Writes a fetched change returning a result, trying twice more; returns `nil` when it still
    /// fails (setting `mustRefetch`) or without writing or setting `mustRefetch` once `stop()` ran.
    private func applyRetryingResult<T: Sendable>(
        generation: UInt64? = nil, _ write: @Sendable () async throws -> T
    ) async -> T? {
        let startGeneration = generation ?? stopGeneration
        for attempt in 0..<3 {
            guard isSameRun(generation: startGeneration) else { return nil }
            do {
                return try await write()
            } catch {
                guard isSameRun(generation: startGeneration) else { return nil }
                if attempt < 2 {
                    await retryWait()
                    guard isSameRun(generation: startGeneration) else { return nil }
                } else {
                    WriteFailures.note("sync.applyFetched", error)
                }
            }
        }
        guard isSameRun(generation: startGeneration) else { return nil }
        mustRefetch = true
        return nil
    }

    /// A change for `zone` whose database didn't open: lost unless fetched again, so the engine's
    /// state stops being saved, unless the profile is gone here (deleted: nothing to write).
    private func unavailable(_ zone: CKRecordZone.ID) async {
        guard let profile = SyncZone.profileID(of: zone) else {
            mustRefetch = true
            return
        }
        if await host?.profileIDs().contains(profile) == true { mustRefetch = true }
    }

    /// A fetch begins.
    public func willFetch() {
        plainZoneFetched = false
    }

    /// A zone's changes finished coming in; `failed`: the zone's fetch ended in an error.
    public func fetchedZone(_ zone: CKRecordZone.ID, failed: Bool) {
        if zone == SyncZone.plain, !failed { plainZoneFetched = true }
    }

    /// A fetch ended: stale local `syncDevice` rows are pruned, when the Plain zone came in whole
    /// (after a failed fetch this device's view of the others may be old); zones iCloud said were
    /// missing come back for profiles still here.
    public func didFetch() async {
        if plainZoneFetched, !mustRefetch { await pruneOtherDevices() }
        plainZoneFetched = false
        guard !missingZones.isEmpty else { return }
        let zones = missingZones
        missingZones = []
        let profiles = Set(await host?.profileIDs() ?? [])
        for zone in zones {
            guard let profile = SyncZone.profileID(of: zone), profiles.contains(profile) else { continue }
            transport?.addPending(zoneSaves: [zone], zoneDeletes: [])
            if let (_, database) = await database(for: zone) { await markEverything(database, zone: zone) }
        }
        await pushOutbox()
    }

    /// Everything in `database` goes up again (a zone lost or reset in iCloud). Not stored, it is
    /// tried again after a rest (`storeWriteRetryDelay`) until it lands, then pushed: iCloud's
    /// copy is never left without the data this device holds.
    private func markEverything(_ database: AppDatabase, zone: CKRecordZone.ID) async {
        do {
            // Only what that zone held: a delete waiting for the other zone keeps its record name.
            try await database.markEverythingForSync(now: now(), kinds: SyncZone.kinds(in: zone))
        } catch {
            WriteFailures.note("sync.markEverything", error)
            // The engine's state is not saved past this, so a quit before the retry lands
            // fetches the reset again at the next launch and marks everything then.
            mustRefetch = true
            Task {
                try? await Task.sleep(for: FixedChoices.storeWriteRetryDelay)
                guard await self.isRunning, let (_, database) = await self.database(for: zone) else { return }
                await self.markEverything(database, zone: zone)
                await self.pushOutbox()
            }
        }
    }

    /// A zone was deleted in iCloud. A profile's zone: the profile was deleted on another device.
    /// `plain` or Personal's (never deleted by Plain): saved again with everything in it.
    public func zoneDeleted(_ zone: CKRecordZone.ID) async {
        if let profile = SyncZone.profileID(of: zone), profile != Profile.defaultID {
            // Deleted with its profile, whose record's deletion deletes it here; otherwise it
            // comes back after this fetch (`didFetch`).
            missingZones.insert(zone)
            return
        }
        transport?.addPending(zoneSaves: [zone], zoneDeletes: [])
        if let (_, database) = await database(for: zone) { await markEverything(database, zone: zone) }
        await pushOutbox()
    }

    /// The user deleted Plain's data in iCloud (Settings > Apple Account > iCloud): it stays
    /// deleted there. This device keeps its data and syncs only what changes from now on. Recording
    /// the purge marker drops any pending device outbox entry in the same write and drops any
    /// queued transport save, falling back to `stopSyncTracking()` on failure with `mustRefetch`.
    public func purged() async {
        let generation = stopGeneration
        devicePurged = true
        deviceRefreshDue = false
        earlyDevices = [:]
        if let deviceID {
            transport?.removePending(saves: [CKRecord.ID(recordName: deviceID, zoneID: SyncZone.plain)])
        }
        guard isRunning else {
            do {
                try await main.recordDevicePurge()
            } catch {
                WriteFailures.note("sync.devicePurged", error)
                if isSameRun(generation: generation) { mustRefetch = true }
            }
            // iCloud holds nothing a history delete held in a profile's database would clear.
            for (profile, database) in await databases() where profile != Profile.defaultID {
                do { try await database.dropHeldHistoryClears() } catch { WriteFailures.note("sync.heldClears", error) }
            }
            return
        }
        do {
            try await main.stopSyncTrackingAfterPurge()
        } catch {
            WriteFailures.note("sync.purge", error)
            guard isRunning, isSameRun(generation: generation) else { return }
            mustRefetch = true
            do {
                try await main.stopSyncTracking(holdingClears: false)
            } catch {
                WriteFailures.note("sync.stopTracking", error)
            }
        }
        guard isRunning, isSameRun(generation: generation) else { return }
        for (profile, database) in await databases() where profile != Profile.defaultID {
            // iCloud holds nothing a held history delete would clear.
            do { try await database.stopSyncTracking(holdingClears: false) } catch { WriteFailures.note("sync.stopTracking", error) }
        }
        guard isRunning, isSameRun(generation: generation) else { return }
        for task in observers.values { task.cancel() }
        observers = [:]
        inflight = [:]
        serverTime = nil
        retiredDeviceIDs = []
        transport?.addPending(zoneSaves: [SyncZone.plain, SyncZone.profile(Profile.defaultID)], zoneDeletes: [])
        // This device's data stays out of the emptied account, as for another account.
        initialized = []
        for (profile, database) in await databases() {
            guard (try? await database.startSyncTracking(account: account, markingExisting: false, now: now())) != nil else { continue }
            transport?.addPending(zoneSaves: [SyncZone.profile(profile)], zoneDeletes: [])
            _ = await initialize(database, profile: profile)
        }
        await host?.otherDevicesChanged()
    }

    /// The encryption keys were reset: iCloud's encrypted data is gone. Everything is saved again
    /// from this device (the local copy is the user's only one).
    public func encryptedDataReset(_ zone: CKRecordZone.ID) async {
        transport?.addPending(zoneSaves: [zone], zoneDeletes: [])
        if let (_, database) = await database(for: zone) { await markEverything(database, zone: zone) }
        await pushOutbox()
    }

    /// Leaving for the background: this device's tabs go now, whatever the interval.
    public func willEnterBackground() async {
        guard isRunning else { return }
        await refreshDeviceIfDue()
        deviceSendScheduled?.cancel()
        deviceSendScheduled = nil
        await pushOutbox(deviceNow: true)
    }
}
