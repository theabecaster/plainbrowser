import BrowserCore
import CloudKit
@testable import CloudSync
import Foundation
import PlainSQLite
@testable import Storage
import Synchronization

/// A stand-in for iCloud's private database: records by id, and the changes each device has not
/// fetched yet. No real iCloud in tests.
final class FakeServer: Sendable {
    private struct State {
        var records: [CKRecord.ID: CKRecord] = [:]
        var saveCounts: [CKRecord.ID: Int] = [:]
        var zones: Set<CKRecordZone.ID> = []
        /// Per device: modifications and deletions not fetched yet.
        var unseen: [String: (modified: [CKRecord.ID], deleted: [(CKRecord.ID, String)])] = [:]
    }
    private let state = Mutex(State())

    /// `fetchesAll`: the device's first fetch brings every record there is, as a new install's
    /// does; otherwise only changes made after this.
    func register(_ device: String, fetchesAll: Bool = false) {
        state.withLock { $0.unseen[device] = (fetchesAll ? Array($0.records.keys) : [], []) }
    }

    func save(_ record: CKRecord, from device: String) {
        state.withLock { state in
            state.records[record.recordID] = record
            state.saveCounts[record.recordID, default: 0] += 1
            for key in state.unseen.keys where key != device {
                state.unseen[key]!.modified.append(record.recordID)
            }
        }
    }

    func delete(_ id: CKRecord.ID, from device: String) {
        state.withLock { state in
            guard let old = state.records.removeValue(forKey: id) else { return }
            for key in state.unseen.keys where key != device {
                state.unseen[key]!.modified.removeAll { $0 == id }
                state.unseen[key]!.deleted.append((id, old.recordType))
            }
        }
    }

    func saveZone(_ zone: CKRecordZone.ID) { _ = state.withLock { $0.zones.insert(zone) } }

    func deleteZone(_ zone: CKRecordZone.ID, from device: String) {
        state.withLock { state in
            state.zones.remove(zone)
            for id in state.records.keys where id.zoneID == zone { state.records[id] = nil }
        }
    }

    func takeUnseen(_ device: String) -> (modified: [CKRecord], deleted: [(CKRecord.ID, String)]) {
        state.withLock { state in
            let unseen = state.unseen[device] ?? ([], [])
            state.unseen[device] = ([], [])
            var seen = Set<CKRecord.ID>()
            let records = unseen.modified.filter { seen.insert($0).inserted }.compactMap { state.records[$0] }
            return (records, unseen.deleted)
        }
    }

    var records: [CKRecord] { state.withLock { Array($0.records.values) } }
    var zones: Set<CKRecordZone.ID> { state.withLock { $0.zones } }

    func records(ofType type: String) -> [CKRecord] { records.filter { $0.recordType == type } }
    func saveCount(for id: CKRecord.ID) -> Int { state.withLock { $0.saveCounts[id, default: 0] } }
}

/// Collects what the coordinator hands the engine, and plays the engine against `FakeServer`.
final class FakeTransport: SyncTransport, Sendable {
    private struct State {
        var saves: [CKRecord.ID] = []
        var deletes: [CKRecord.ID] = []
        var zoneSaves: [CKRecordZone.ID] = []
        var zoneDeletes: [CKRecordZone.ID] = []
        var fetchRequests = 0
        var ended = false
    }
    private let state = Mutex(State())

    var hasEnded: Bool { state.withLock { $0.ended } }
    func end() { state.withLock { $0.ended = true } }

    func fetchSoon() { state.withLock { $0.fetchRequests += 1 } }

    func addPending(saves: [CKRecord.ID], deletes: [CKRecord.ID]) {
        state.withLock { state in
            for id in saves where !state.saves.contains(id) { state.saves.append(id) }
            for id in deletes where !state.deletes.contains(id) { state.deletes.append(id) }
        }
    }

    func removePending(saves: [CKRecord.ID]) {
        state.withLock { $0.saves.removeAll { saves.contains($0) } }
    }

    func addPending(zoneSaves: [CKRecordZone.ID], zoneDeletes: [CKRecordZone.ID]) {
        state.withLock { state in
            state.zoneSaves.append(contentsOf: zoneSaves)
            state.zoneDeletes.append(contentsOf: zoneDeletes)
        }
    }

    var pendingSaves: [CKRecord.ID] { state.withLock { $0.saves } }
    var pendingDeletes: [CKRecord.ID] { state.withLock { $0.deletes } }
    var zoneSaves: [CKRecordZone.ID] { state.withLock { $0.zoneSaves } }
    var zoneDeletes: [CKRecordZone.ID] { state.withLock { $0.zoneDeletes } }
    var fetchRequests: Int { state.withLock { $0.fetchRequests } }

    /// One send that iCloud refuses: every pending save is built, as the engine does, then
    /// reported failed with `code`. Returns the records that failed.
    @discardableResult
    func failSends(_ coordinator: SyncCoordinator, with code: CKError.Code) async -> [CKRecord] {
        let saves = state.withLock { state in
            defer { state.saves = [] }
            return state.saves
        }
        var failed: [CKRecord] = []
        for id in saves {
            if let record = await coordinator.record(for: id) { failed.append(record) }
        }
        await coordinator.sent(saved: [], failedSaves: failed.map { ($0, CKError(code)) }, deleted: [], failedDeletes: [])
        return failed
    }

    /// The first half of a send that is still on its way: every pending save is taken and built,
    /// as the engine builds a batch. `land` ends it.
    func takeOff(_ coordinator: SyncCoordinator) async -> [CKRecord] {
        let saves = state.withLock { state in
            defer { state.saves = [] }
            return state.saves
        }
        var built: [CKRecord] = []
        for id in saves {
            if let record = await coordinator.record(for: id) { built.append(record) }
        }
        return built
    }

    /// The batch `takeOff` built reaches iCloud. As the engine may, it drops every pending save of
    /// those records (one queued while they flew included) before it reports them saved.
    func land(_ records: [CKRecord], _ coordinator: SyncCoordinator, to server: FakeServer, as device: String) async {
        for record in records { server.save(record, from: device) }
        let ids = Set(records.map(\.recordID))
        state.withLock { $0.saves.removeAll { ids.contains($0) } }
        await coordinator.sent(saved: records, failedSaves: [], deleted: [], failedDeletes: [])
    }

    /// One send, as CKSyncEngine does it: zones first, then each pending record built at send time.
    func send(_ coordinator: SyncCoordinator, to server: FakeServer, as device: String) async {
        let (saves, deletes, zoneSaves, zoneDeletes) = state.withLock { state in
            defer { state = State(fetchRequests: state.fetchRequests) }
            return (state.saves, state.deletes, state.zoneSaves, state.zoneDeletes)
        }
        for zone in zoneSaves { server.saveZone(zone) }
        for zone in zoneDeletes { server.deleteZone(zone, from: device) }
        var saved: [CKRecord] = []
        for id in saves {
            guard let record = await coordinator.record(for: id) else { continue }
            server.save(record, from: device)
            saved.append(record)
        }
        // Deletes the batch building turned up (a thing gone since it was queued).
        let more = state.withLock { state in
            defer { state.deletes = [] }
            return state.deletes
        }
        for id in deletes + more { server.delete(id, from: device) }
        await coordinator.sent(saved: saved, failedSaves: [], deleted: deletes + more, failedDeletes: [])
    }
}

/// The app's side for one device: its profile list and databases.
final class FakeHost: SyncHost, Sendable {
    private struct State {
        var profiles: [ProfileID] = [Profile.defaultID]
        var applied: [RemoteProfile] = []
        var deleted: [ProfileID] = []
        var iCloudFull = false
        var running = false
        var databases: [ProfileID: AppDatabase] = [:]
        /// Profiles whose database won't open (a disk error, a late open).
        var unavailable: Set<ProfileID> = []
        var onDevicesChanged: (@Sendable () async -> Void)?
        var onProfileIDs: (@Sendable () async -> Void)?
    }
    private let state = Mutex(State())
    let main: AppDatabase

    init(main: AppDatabase) {
        self.main = main
    }

    func applyRemoteProfiles(_ profiles: [RemoteProfile]) async -> Bool {
        state.withLock { state in
            state.applied.append(contentsOf: profiles)
            for profile in profiles where !state.profiles.contains(profile.id) { state.profiles.append(profile.id) }
        }
        return true
    }

    func deleteRemoteProfile(_ id: ProfileID) async -> Bool {
        state.withLock { state in
            state.deleted.append(id)
            state.profiles.removeAll { $0 == id }
            state.databases[id] = nil
        }
        return true
    }

    /// Runs what `onNextProfileIDs` left first, once.
    func profileIDs() async -> [ProfileID] {
        let run = state.withLock { state in
            defer { state.onProfileIDs = nil }
            return state.onProfileIDs
        }
        await run?()
        return state.withLock { $0.profiles }
    }

    func onNextProfileIDs(_ run: @escaping @Sendable () async -> Void) { state.withLock { $0.onProfileIDs = run } }

    func database(for id: ProfileID) async -> AppDatabase? {
        if id == Profile.defaultID { return main }
        if state.withLock({ $0.unavailable.contains(id) }) { return nil }
        if let database = state.withLock({ $0.databases[id] }) { return database }
        guard state.withLock({ $0.profiles.contains(id) }), let database = try? AppDatabase.inMemory() else { return nil }
        return state.withLock { state in
            if let existing = state.databases[id] { return existing }
            state.databases[id] = database
            return database
        }
    }

    /// Runs what `onNextDevicesChange` left, once.
    func otherDevicesChanged() async {
        let run = state.withLock { state in
            defer { state.onDevicesChanged = nil }
            return state.onDevicesChanged
        }
        await run?()
    }

    func onNextDevicesChange(_ run: @escaping @Sendable () async -> Void) { state.withLock { $0.onDevicesChanged = run } }
    func iCloudFull() async { state.withLock { $0.iCloudFull = true } }
    func syncRunning(_ running: Bool) async { state.withLock { $0.running = running } }

    var applied: [RemoteProfile] { state.withLock { $0.applied } }
    var deleted: [ProfileID] { state.withLock { $0.deleted } }
    var isFull: Bool { state.withLock { $0.iCloudFull } }

    func addProfile(_ id: ProfileID) { state.withLock { $0.profiles.append(id) } }
    func setUnavailable(_ id: ProfileID, _ unavailable: Bool) {
        state.withLock { if unavailable { $0.unavailable.insert(id) } else { $0.unavailable.remove(id) } }
    }
}

/// The Keychain item that outlives the app, in memory.
final class FakeInstallID: SyncInstallIDStore {
    struct Failure: Error {}

    private struct State {
        var value: String?
        var failsRead = false
        var failsWrite = false
        var reads = 0
        var writes: [String] = []
    }
    private let state = Mutex(State())

    var failsRead: Bool {
        get { state.withLock { $0.failsRead } }
        set { state.withLock { $0.failsRead = newValue } }
    }

    var failsWrite: Bool {
        get { state.withLock { $0.failsWrite } }
        set { state.withLock { $0.failsWrite = newValue } }
    }

    var reads: Int { state.withLock { $0.reads } }
    var writes: [String] { state.withLock { $0.writes } }

    func read() throws -> String? {
        let (value, failed) = state.withLock { state -> (String?, Bool) in
            state.reads += 1
            return (state.value, state.failsRead)
        }
        if failed { throw Failure() }
        return value
    }

    func write(_ id: String) throws {
        let failed = state.withLock { state -> Bool in
            if state.failsWrite { return true }
            state.value = id
            state.writes.append(id)
            return false
        }
        if failed { throw Failure() }
    }
}

/// A clock the test moves.
final class FakeClock: Sendable {
    private let date = Mutex(Date())
    var now: Date { date.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { date.withLock { $0 = $0.addingTimeInterval(seconds) } }
    func set(_ newDate: Date) { date.withLock { $0 = newDate } }
}

/// One simulated device: its database, coordinator and engine stand-in.
struct FakeDevice {
    let name: String
    let database: AppDatabase
    let host: FakeHost
    let coordinator: SyncCoordinator
    let transport = FakeTransport()

    init(
        _ name: String, server: FakeServer, installID: (any SyncInstallIDStore)? = nil, database: AppDatabase? = nil,
        fetchesAll: Bool = false, now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        self.name = name
        self.database = try database ?? AppDatabase.inMemory()
        host = FakeHost(main: self.database)
        coordinator = SyncCoordinator(
            main: self.database, host: host, device: SyncDeviceInfo(name: name, kind: .phone), installID: installID, now: now)
        server.register(name, fetchesAll: fetchesAll)
    }

    func start(account: String = "account-1") async {
        await coordinator.attach(transport)
        await coordinator.start(account: account)
    }

    /// Pushes the outbox and sends it.
    func send(to server: FakeServer) async {
        await coordinator.pushOutbox(deviceNow: true)
        await transport.send(coordinator, to: server, as: name)
    }

    func fetch(from server: FakeServer) async {
        let unseen = server.takeUnseen(name)
        await coordinator.fetched(modifications: unseen.modified, deletions: unseen.deleted)
    }

    /// A fetch's end, the Plain zone fetched (`failed`: with an error).
    func endFetch(plainZoneFailed failed: Bool = false) async {
        await coordinator.fetchedZone(SyncZone.plain, failed: failed)
        await coordinator.didFetch()
    }

    /// A full round: send, then fetch.
    func sync(_ server: FakeServer) async {
        await send(to: server)
        await fetch(from: server)
    }
}

extension AppDatabase {
    /// An open (or archived) tab row, as the tab writer stores it.
    func insertTestTab(url: URL, title: String, archived: Bool = false, profile: ProfileID = Profile.defaultID) async throws {
        try await writer.write { db in
            try db.execute(
                sql: """
                INSERT INTO tab (id, url, title, position, lastActiveAt, isArchived, profileID)
                VALUES (?, ?, ?, 0, ?, ?, ?)
                """,
                arguments: [UUID().uuidString, url.absoluteString, title, Date(), archived, profile.uuidString]
            )
        }
    }

    func insertTestProfile(id: ProfileID, name: String, position: Int) async throws {
        try await writer.write { db in
            try db.execute(sql: "INSERT INTO profile (id, name, position) VALUES (?, ?, ?)", arguments: [id.uuidString, name, position])
        }
    }

    func deleteTestProfile(id: ProfileID) async throws {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM profile WHERE id = ?", arguments: [id.uuidString])
        }
    }
}
