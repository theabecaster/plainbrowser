import BrowserCore
import CloudKit
import CryptoKit
import Foundation
import os
import PerfSignposts
import Storage
import Synchronization

/// iCloud sync over CKSyncEngine (docs/decisions.md, "iCloud sync"). The engine moves records
/// between the user's private database and `SyncCoordinator`, which holds every rule. Made once
/// per app, after launch has settled, and only when the app has its iCloud container and the
/// user's iCloud is on for Plain. The off switch is the system's (Settings > Apple Account >
/// iCloud > Plain); Plain has none.
public final class CloudKitSync: Sendable {
    /// The engine's state, kept in the main database.
    static let engineStateKey = "engine"

    private let container: CKContainer
    private let coordinator: SyncCoordinator
    private let main: AppDatabase
    private let state = OSAllocatedUnfairLock<Engine?>(initialState: nil)
    private let observer = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    /// The container the app is signed for (`PlainCloudContainer` in Info.plist), or nil: never in
    /// an isolated test run (UI and perf tests run on the owner's phone and must never sync), and
    /// not in a build without the container.
    public static func containerIdentifier(bundle: Bundle = .main) -> String? {
        guard !TestIsolation.isActive,
              let identifier = bundle.object(forInfoDictionaryKey: "PlainCloudContainer") as? String,
              identifier.hasPrefix("iCloud.")
        else { return nil }
        return identifier
    }

    /// What iCloud sync sets on the database as part of its opening (`AppServices.openDatabase`).
    public static func holdCachedDevices(in main: AppDatabase) {
        main.holdOtherDevices()
        let cachedInstallID = CachedInstallID()
        main.setInstallIDProvider { cachedInstallID.read() }
    }

    public init(containerIdentifier: String, main: AppDatabase, host: any SyncHost, device: SyncDeviceInfo) {
        container = CKContainer(identifier: containerIdentifier)
        self.main = main
        Self.holdCachedDevices(in: main)
        coordinator = SyncCoordinator(main: main, host: host, device: device, installID: KeychainSyncInstallID.make())
    }

    /// Starts when iCloud is available for Plain, and again whenever the account changes (a sign
    /// in after launch). Returns at once.
    public func start() {
        observer.withLock { task in
            guard task == nil else { return }
            task = Task(priority: .background) { [weak self] in
                for await _ in NotificationCenter.default.notifications(named: .CKAccountChanged) {
                    await self?.checkAccount()
                }
            }
        }
        Task(priority: .background) { await checkAccount() }
    }

    /// Asks the engine to fetch now (the app came to the foreground). iCloud's pushes can be late,
    /// so a return to Plain is its own reason to look. Not in Low Power Mode: the engine's own
    /// schedule is enough there.
    public func fetchSoon() {
        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            // A start that an outage stopped (the account status or record id unknown) is tried
            // again on each return.
            guard let engine = state.withLock({ $0 })?.engine else { return await checkAccount() }
            guard await coordinator.isRunning else { return await startCoordinator() }
            guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
            try? await engine.fetchChanges()
        }
    }

    /// Leaving for the background: this device's tabs and anything waiting go now.
    public func willEnterBackground() {
        guard let engine = state.withLock({ $0 })?.engine else { return }
        Task(priority: .utility) { [coordinator] in
            await coordinator.willEnterBackground()
            try? await engine.sendChanges()
        }
    }

    private func checkAccount() async {
        let status = (try? await container.accountStatus()) ?? .couldNotDetermine
        let signposter = Signposts.signposter
        switch AccountCheck.after(status, engineMade: state.withLock { $0 } != nil) {
        case .keep:
            return
        case .stop:
            signposter.emitEvent(Signposts.syncAccount, "unavailable")
            state.withLock { current in
                current?.end()
                current = nil
            }
            await coordinator.stop()
            return
        case .start:
            break
        }
        let saved = try? await main.syncState(Self.engineStateKey)
        let serialization = saved.flatMap { try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
        let engine = Engine(
            database: container.privateCloudDatabase, state: serialization, coordinator: coordinator, main: main
        ) { [weak self] in await self?.startCoordinator() }
        let made = state.withLock { current -> Bool in
            guard current == nil else { return false }
            current = engine
            return true
        }
        guard made else { return }
        await coordinator.attach(engine)
        await startCoordinator()
    }

    /// Starts the coordinator for the account signed in now.
    private func startCoordinator() async {
        await coordinator.start(lookup: { [container] in
            (try? await container.userRecordID()).map { Self.fingerprint(ofAccount: $0.recordName) }
        })
    }

    /// A fingerprint, not the id itself: only "same account or not" is ever asked. Every database
    /// keeps the one it started with, so it must never change between releases: a new one would
    /// read as another account, whose data stays out of iCloud.
    static func fingerprint(ofAccount recordName: String) -> String {
        SHA256.hash(data: Data(recordName.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Reads this phone's kept sync install id from the Keychain on demand (off the main thread) and
/// caches the first non-nil value.
private final class CachedInstallID: Sendable {
    private let cached = Mutex<String?>(nil)

    func read() -> String? {
        if let id = cached.withLock({ $0 }) { return id }
        guard let id = try? KeychainSyncInstallID.make()?.read() else { return nil }
        return cached.withLock { value -> String? in
            if value == nil { value = id }
            return value
        }
    }
}

/// What a look at the iCloud account leads to (`CloudKitSync.checkAccount`): at launch, on every
/// account change and on a return to the app after an outage.
enum AccountCheck: Equatable {
    /// Signed in and no engine yet: make it and start the coordinator.
    case start
    /// A confirmed sign-out (or iCloud off for Plain, or restricted): sync stops and lets go of
    /// what it kept, also on a launch after the user signed out while Plain was not running.
    case stop
    /// Nothing changes: the engine is made already, or iCloud could not tell (offline, a
    /// moment's outage).
    case keep

    static func after(_ status: CKAccountStatus, engineMade: Bool) -> AccountCheck {
        switch status {
        case .available: engineMade ? .keep : .start
        case .noAccount, .restricted: .stop
        default: .keep
        }
    }
}

/// CKSyncEngine and its delegate: hands events to the coordinator and keeps the engine's state.
final class Engine: CKSyncEngineDelegate, SyncTransport, Sendable {
    private let coordinator: SyncCoordinator
    private let main: AppDatabase
    /// Starts the coordinator for the account now signed in (a sign-in or a switch).
    private let signedIn: @Sendable () async -> Void
    private let made = OSAllocatedUnfairLock<CKSyncEngine?>(initialState: nil)
    private let fetchInterval = OSAllocatedUnfairLock<OSSignpostIntervalState?>(initialState: nil)
    private let sendInterval = OSAllocatedUnfairLock<OSSignpostIntervalState?>(initialState: nil)

    private let ended = OSAllocatedUnfairLock(initialState: false)

    var engine: CKSyncEngine? { made.withLock { $0 } }
    var hasEnded: Bool { ended.withLock { $0 } }

    func end() { ended.withLock { $0 = true } }

    init(
        database: CKDatabase, state: CKSyncEngine.State.Serialization?, coordinator: SyncCoordinator, main: AppDatabase,
        signedIn: @escaping @Sendable () async -> Void
    ) {
        self.coordinator = coordinator
        self.main = main
        self.signedIn = signedIn
        var configuration = CKSyncEngine.Configuration(database: database, stateSerialization: state, delegate: self)
        configuration.automaticallySync = true
        let engine = CKSyncEngine(configuration)
        made.withLock { $0 = engine }
    }

    // MARK: SyncTransport

    func fetchSoon() {
        guard let engine else { return }
        Task(priority: .utility) { try? await engine.fetchChanges() }
    }

    func addPending(saves: [CKRecord.ID], deletes: [CKRecord.ID]) {
        guard !saves.isEmpty || !deletes.isEmpty else { return }
        engine?.state.add(pendingRecordZoneChanges: saves.map { .saveRecord($0) } + deletes.map { .deleteRecord($0) })
    }

    func removePending(saves: [CKRecord.ID]) {
        engine?.state.remove(pendingRecordZoneChanges: saves.map { .saveRecord($0) })
    }

    func addPending(zoneSaves: [CKRecordZone.ID], zoneDeletes: [CKRecordZone.ID]) {
        guard !zoneSaves.isEmpty || !zoneDeletes.isEmpty else { return }
        engine?.state.add(
            pendingDatabaseChanges: zoneSaves.map { .saveZone(CKRecordZone(zoneID: $0)) } + zoneDeletes.map { .deleteZone($0) })
    }

    // MARK: CKSyncEngineDelegate

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard !hasEnded else { return }
        let signposter = Signposts.signposter
        switch event {
        case .stateUpdate(let update):
            // Written after the fetched changes it follows were applied (events arrive in order
            // and each is awaited), so a crash refetches rather than skips. Not at all once a
            // fetched change failed to write, nor while one waits for the account to be stored:
            // the next launch fetches it again.
            guard await coordinator.savesEngineState else { return }
            if let data = try? JSONEncoder().encode(update.stateSerialization) {
                await coordinator.saveEngineState(data, from: self)
            }
        case .accountChange(let change):
            switch change.changeType {
            case .signIn:
                signposter.emitEvent(Signposts.syncAccount, "signIn")
                await signedIn()
            case .signOut:
                signposter.emitEvent(Signposts.syncAccount, "signOut")
                await coordinator.stop()
            case .switchAccounts:
                signposter.emitEvent(Signposts.syncAccount, "switch")
                await coordinator.stop()
                await signedIn()
            @unknown default:
                break
            }
        case .fetchedDatabaseChanges(let changes):
            for deletion in changes.deletions {
                switch deletion.reason {
                case .deleted: await coordinator.zoneDeleted(deletion.zoneID)
                case .purged: await coordinator.purged()
                case .encryptedDataReset: await coordinator.encryptedDataReset(deletion.zoneID)
                @unknown default: await coordinator.zoneDeleted(deletion.zoneID)
                }
            }
        case .fetchedRecordZoneChanges(let changes):
            await coordinator.fetched(
                modifications: changes.modifications.map(\.record),
                deletions: changes.deletions.map { ($0.recordID, $0.recordType) }, from: self)
        case .sentRecordZoneChanges(let sent):
            await coordinator.sent(
                saved: sent.savedRecords,
                failedSaves: sent.failedRecordSaves.map { ($0.record, $0.error) },
                deleted: sent.deletedRecordIDs,
                failedDeletes: sent.failedRecordDeletes.map { ($0.key, $0.value) })
        case .willFetchChanges:
            await coordinator.willFetch()
            fetchInterval.withLock { $0 = signposter.beginInterval(Signposts.syncFetch, id: signposter.makeSignpostID()) }
        case .didFetchChanges:
            await coordinator.didFetch()
            if let interval = fetchInterval.withLock({ state -> OSSignpostIntervalState? in defer { state = nil }; return state }) {
                signposter.endInterval(Signposts.syncFetch, interval)
            }
        case .willSendChanges:
            sendInterval.withLock { $0 = signposter.beginInterval(Signposts.syncSend, id: signposter.makeSignpostID()) }
        case .didSendChanges:
            if let interval = sendInterval.withLock({ state -> OSSignpostIntervalState? in defer { state = nil }; return state }) {
                signposter.endInterval(Signposts.syncSend, interval)
            }
        case .didFetchRecordZoneChanges(let fetched):
            await coordinator.fetchedZone(fetched.zoneID, failed: fetched.error != nil)
        case .sentDatabaseChanges, .willFetchRecordZoneChanges:
            break
        @unknown default:
            break
        }
    }

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let scope = context.options.scope
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { scope.contains($0) }
        guard !pending.isEmpty else { return nil }
        let batch = Array(pending.prefix(FixedChoices.syncBatchSize))
        let coordinator = coordinator
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: batch) { id in
            await coordinator.record(for: id)
        }
    }

    /// The profile list first, so a profile's data finds its profile on this device.
    func nextFetchChangesOptions(
        _ context: CKSyncEngine.FetchChangesContext, syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.FetchChangesOptions {
        var options = context.options
        options.prioritizedZoneIDs = [SyncZone.plain]
        return options
    }
}
