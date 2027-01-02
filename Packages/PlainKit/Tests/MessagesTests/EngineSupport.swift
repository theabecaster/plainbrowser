import BrowserCore
import Darwin
import Foundation
import PlainSQLite
@testable import Messages
import MessagesCore
import Synchronization
import Testing

actor Probe {
    private(set) var account = MessagesAccountState.loading
    private(set) var connection = MessagesConnection.offline
    private(set) var conversations: [ConversationSummary] = []
    private(set) var requests: [FriendRequest] = []
    private(set) var friends: [Friend] = []
    private(set) var blocked: Set<String> = []
    private(set) var unsent = 0
    /// The highest unsent count seen: tells a count that went back to zero from the starting zero.
    private(set) var unsentPeak = 0
    /// Read in one turn, so no event lands between the two values.
    var unsentCleared: Bool { unsent == 0 && unsentPeak >= 1 }
    private(set) var changes = 0
    private(set) var profile = MessagesProfile()
    private(set) var photos: [String: ProfilePhotoFile] = [:]
    private(set) var setupStep = MessagesSetupStep.publishing
    private(set) var setupSteps: [MessagesSetupStep] = []
    private(set) var sessionEnd: MessagesSessionEnd?
    /// The handles typing in each conversation, in the order told.
    private(set) var typing: [String: [String]] = [:]
    /// Each event as its handles joined by ",".
    private(set) var typingEvents: [String] = []
    private(set) var profileWhenReady: MessagesProfile?
    private(set) var joinAvailability = JoinAvailability.none
    private(set) var joinCode = JoinCodeState.idle
    private(set) var joinCodes: [JoinCodeState] = []
    private(set) var pendingJoins: [PendingJoin] = []
    private(set) var hasLoss = false
    private(set) var history = MessagesHistoryState.here
    /// Every change of `history`.
    private(set) var histories: [MessagesHistoryState] = []
    /// At some moment the list had no chat, and nothing said that more may come.
    private(set) var saidEmpty = false
    private weak var engine: MessagesEngine?
    private var task: Task<Void, Never>?

    func attach(_ engine: MessagesEngine) {
        self.engine = engine
        let events = engine.events()
        task = Task { [weak self] in
            for await event in events { await self?.apply(event) }
        }
    }

    func stop() { task?.cancel() }

    private func apply(_ event: MessagesBackendEvent) {
        defer { if account.isReady, history == .here, conversations.isEmpty { saidEmpty = true } }
        switch event {
        case .account(let v):
            account = v
            if v.isReady, profileWhenReady == nil { profileWhenReady = profile }
        case .profile:
            if let engine { profile = engine.publishedProfile }
        case .photos(let v): photos = v
        case .setupStep(let v):
            setupStep = v
            if setupSteps.last != v { setupSteps.append(v) }
        case .sessionEnd(let v): sessionEnd = v
        case .connection(let v): connection = v
        case .conversations(let v): conversations = v
        case .requests(let v): requests = v
        case .friends(let v): friends = v
        case .blocked(let v): blocked = v
        case .unsentCount(let v):
            unsent = v
            unsentPeak = max(unsentPeak, v)
        case .messagesChanged: changes += 1
        case .typing(let id, let people):
            typing[id] = people.isEmpty ? nil : people.map(\.handle)
            typingEvents.append(people.map(\.handle).joined(separator: ","))
        case .joinAvailability(let v): joinAvailability = v
        case .joinCode(let v):
            joinCode = v
            joinCodes.append(v)
        case .pendingJoins(let v): pendingJoins = v
        case .loss(let v): hasLoss = v
        case .history(let v):
            if history != v { histories.append(v) }
            history = v
        default: break
        }
    }
}

struct TimedOut: Error, CustomStringConvertible {
    let what: String
    var description: String { "timed out waiting for \(what)" }
}

/// Returns as soon as the condition holds, so the default is roomy: a loaded Mac can take over 10 s
/// for an enrollment or a photo's round trip.
func eventually(_ what: String, seconds: Double = 30, _ condition: @Sendable () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw TimedOut(what: what)
}

/// Each of these phones of one account has told the others what it takes (docs/messages-storage.md S12.9),
/// and nothing of that is on its way. The word is a bundle as well: a hold, a refusal or a count of "the
/// next bundle" could otherwise meet it. One that a send cut off rests for an hour; not here.
func haveToldEachOther(_ phones: TestDevice...) async throws {
    var ids = Set<String>()
    for d in phones { ids.insert(try #require(await d.engine.own?.device).uuidString) }
    for d in phones { try await eventually("it has told the others") { [ids] in await d.engine.hasToldForTest(ids) } }
}

private extension MessagesEngine {
    func hasToldForTest(_ phones: Set<String>) async -> Bool {
        guard let store = scope?.store, let own = own?.device.uuidString else { return false }
        let told = try? await store.read { db in
            try String.fetchAll(db, sql: "SELECT j.value FROM engine_value e, json_each(e.value, '$.devices') j WHERE e.key = 'can.told'")
        }
        if let told, scope?.ownWord == nil, phones.subtracting([own]).isSubset(of: told) { return true }
        try? await store.write { db in try db.setEngineValue(WordRest.key, nil) }
        await tellOwnDevices()
        return false
    }
}

/// `text` is delivered and its receipt is off the receiver's hands. A text shows before its receipt
/// leaves, so a refusal of "the next bundle" could otherwise meet the receipt.
func receiptIsIn(for text: String, from sender: TestDevice, to receiver: TestDevice, in chat: String) async throws {
    try await eventually("the receipt for \(text) is in") {
        guard await sender.item(text, in: chat)?.delivery ?? .sending >= .delivered else { return false }
        let store = await receiver.engine.store
        return (try? await store?.read { db in try db.int("SELECT count(*) FROM outbox") }) == 0
    }
}

private final class WithinBox<T: Sendable>: Sendable {
    let result = Mutex<Result<T, any Error>?>(nil)
}

/// On a timeout, throws and leaves the stuck task running instead of awaiting it.
func within<T: Sendable>(
    _ what: String, seconds: Double = 20, _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let box = WithinBox<T>()
    Task {
        let outcome: Result<T, any Error>
        do {
            outcome = .success(try await operation())
        } catch {
            outcome = .failure(error)
        }
        box.result.withLock { $0 = outcome }
    }
    try await eventually(what, seconds: seconds) {
        box.result.withLock { $0 != nil }
    }
    guard let outcome = box.result.withLock({ $0 }) else {
        throw TimedOut(what: what)
    }
    return try outcome.get()
}

extension MessagesEngine {
    /// Plain closed. Sign-up starts the loops by itself (`setHandle`), so `Pair.make(activate:
    /// false)` alone leaves both phones connected and sending. Stops the loops, then waits until
    /// the stream, the outbox and the work they leave behind have ended. `setActive(true)` opens
    /// Plain again.
    func closeForTest() async throws {
        let running = [streamTask, outboxTask].compactMap { $0 }
        active = false
        stopLoops()
        let done = Flag()
        Task {
            for task in running { await task.value }
            done.set()
        }
        try await eventually("the loops to end") { done.isSet }
        try await eventually("the loops' own work to end") { await self.loopsWorkEnded }
    }

    /// No history or account-data sync, connect work, batch's request or snapshot write under way.
    var loopsWorkEnded: Bool {
        !historyReading && !historyFlushing && !historyFlushScheduled && !profileSyncing && !settingsSyncing && !snapshotWriting
            && accountDataSyncs == 0 && connectWorks == 0 && scope?.telling == nil
    }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

struct TestDevice: Sendable {
    let engine: MessagesEngine
    let probe: Probe
    let secrets: InMemorySecretStore

    static func make(
        transport: any MessagesTransport, baseURL: URL, secret: String?, secrets: InMemorySecretStore = InMemorySecretStore(),
        directory: URL? = nil, sleep: (@Sendable (TimeInterval) async -> Void)? = nil,
        revocationSleep: (@Sendable (TimeInterval) async -> Void)? = nil,
        now: (@Sendable () -> UInt64)? = nil,
        shared: MessagesSharedFiles? = nil, cloud: InMemorySecretStore? = nil, keyWait: TimeInterval = 0.4,
        enrollRetry: TimeInterval? = nil, bootHold: (@Sendable () async -> Void)? = nil,
        prepare: (@Sendable (MessagesEngine) async -> Void)? = nil,
        serverTime: ServerTime = ServerTime(),
        signOutFlushWait: TimeInterval = FixedChoices.messagesSignOutFlushWait,
        countdownLabelShortener: (any CountdownLabelShortening)? = nil,
        configure: (@Sendable (inout MessagesEngineConfiguration) -> Void)? = nil
    ) async -> TestDevice {
        // With `cloud`, the account key lives in a store the person's devices share (iCloud
        // Keychain).
        let store: any SecretStore = cloud.map { SyncedSecretStore(local: secrets, cloud: $0) } ?? secrets
        var config = MessagesEngineConfiguration(
            server: .dev, directory: directory, clientHeader: "ios/1/1", secrets: store, transport: transport, devAuthSecret: secret,
            serverTime: serverTime
        )
        config.accountKeyWait = keyWait
        config.accountKeyPoll = 0.05
        // Tests count requests, so setup retries by itself only where a test asks for it.
        config.enrollRetryDelay = enrollRetry
        config.historyUploadDelay = 0.02
        config.historyCutPause = 0.02
        config.historyBatchPause = 0.02
        // A busy test Mac is not a slow link.
        config.slowPost = .seconds(60)
        config.signOutFlushWait = signOutFlushWait
        config.baseURL = baseURL
        config.shared = shared
        config.countdownLabelShortener = countdownLabelShortener
        // Typing's waits poll, so they end soon after a test moves the clock.
        config.typingWait = { _ in try? await Task.sleep(for: .milliseconds(10)) }
        // The middle, where a wait has its plain length.
        config.random = { 0.5 }
        if let sleep { config.sleep = sleep }
        if let revocationSleep { config.revocationSleep = revocationSleep }
        if let now { config.now = now }
        configure?(&config)
        let engine = MessagesEngine(config)
        // Before anything boots the engine: an enrolled phone's store opens only once this returns.
        if let bootHold { await engine.setBootHold(bootHold) }
        // The probe boots it: a fault set after `make` may come too late.
        if let prepare { await prepare(engine) }
        let probe = Probe()
        await probe.attach(engine)
        return TestDevice(engine: engine, probe: probe, secrets: secrets)
    }

    func signUp(name: String, handle: String) async throws {
        try await engine.signInForDevelopment(name: name)
        try await eventually("the handle step") { if case .needsHandle = await probe.account { true } else { false } }
        try await engine.setHandle(handle)
        try await eventually("enrollment") { await probe.account.isReady }
    }

    var accountID: String {
        get async { await probe.account.account?.id ?? "" }
    }

    /// A DM made by someone else arrives as a request.
    func acceptRequest(_ conversation: String) async throws {
        try await eventually("the request arrives") { await probe.requests.contains { $0.id == conversation && $0.direction == .incoming } }
        try await engine.accept(requestID: conversation)
    }

    /// A card waits up to `FixedChoices.messagesCardUploadWait` for its picture's upload, with its
    /// outbox row held and never tried (`attempts` 0). A row that failed a try waits out a retry
    /// instead.
    static func cardWaitsForItsPicture(_ engine: MessagesEngine, now: Int64) async -> Bool {
        // Asked from any engine's wait: inside another engine's session binding, this store would
        // read as none.
        guard let store = await MessagesEngine.$bound.withValue(nil, operation: { await engine.store }) else { return false }
        return ((try? await store.read { db in
            try db.int(
                """
                SELECT 1 FROM outbox o JOIN message m ON m.id = o.message_id
                WHERE o.kind = 0 AND o.state = 1 AND o.attempts = 0 AND o.next_attempt_at > ? AND m.card_url IS NOT NULL LIMIT 1
                """,
                [now]
            )
        }) ?? nil) != nil
    }

    func texts(in conversation: String) async -> [String] {
        // A key change row is this device's own line, not a message.
        await engine.messages(conversationID: conversation, limit: 200).items.filter { !$0.isKeyChangeRow }.map { item in
            switch item.content {
            case .text(let t): t
            case .card(let c, let t): "card:\(c.url.absoluteString):\(t ?? "")"
            case .media(let items, let t): "media:\(items.count):\(t ?? "")"
            case .file(let f, let t): "file:\(f.name ?? ""):\(t ?? "")"
            case .unsent: "<unsent>"
            case .unreadable: "<unreadable>"
            case .unsupported: "<unsupported>"
            case .notice(let n): "<notice:\(n)>"
            }
        }
    }

    /// Without this device's own lines: a group's notices are lines, not messages.
    func said(in conversation: String) async -> [String] {
        await texts(in: conversation).filter { !$0.hasPrefix("<notice:") }
    }

    func item(_ text: String, in conversation: String) async -> MessageItem? {
        await engine.messages(conversationID: conversation, limit: 200).items.first { $0.text == text }
    }

    func send(_ text: String, in conversation: String, replyTo: String? = nil) async -> String {
        let id = Identifiers.makeClientID(nowMs: await engine.nowMs).uuidString
        await engine.send(OutgoingMessage(text: text, replyTo: replyTo), id: id, sentAt: Date(), conversationID: conversation)
        return id
    }
}

extension MessageItem {
    var isKeyChangeRow: Bool { if case .notice(.keyChanged) = content { true } else { false } }

    var keyChange: MessageItem.KeyChange? { if case .notice(.keyChanged(let change)) = content { change } else { nil } }
}

struct SeveralAccountKeys: Error { let count: Int }

extension SecretStore {
    /// An error when there are several, so a test never picks one of many by chance.
    func accountKey(_ account: ID16) throws -> AccountKey? {
        let keys = try accountKeys(account)
        guard keys.count <= 1 else { throw SeveralAccountKeys(count: keys.count) }
        return keys.first
    }
}

/// Only the account key syncs: it is in `cloud`, which the person's devices share.
final class SyncedSecretStore: SecretStore, @unchecked Sendable {
    let local: InMemorySecretStore
    let cloud: InMemorySecretStore

    init(local: InMemorySecretStore, cloud: InMemorySecretStore) {
        self.local = local
        self.cloud = cloud
    }

    private func store(_ item: SecretItem) -> InMemorySecretStore { item.synchronizable ? cloud : local }
    func read(_ item: SecretItem) throws -> Data? { try store(item).read(item) }
    func write(_ item: SecretItem, _ value: Data) throws { try store(item).write(item, value) }
    func delete(_ item: SecretItem) throws { try store(item).delete(item) }
    func prekeyIDs() throws -> [ID16] { try local.prekeyIDs() }
    func syncedAccountKeyIDs(_ account: ID16) throws -> [Bytes32] { try cloud.syncedAccountKeyIDs(account) }
    func localAccountKeyAccounts() throws -> [ID16] { try local.localAccountKeyAccounts() }
    func keptAccountKeyIDs(_ account: ID16) throws -> [Bytes32] { try local.keptAccountKeyIDs(account) }
    func resetProofNames() throws -> [ResetProofName] { try local.resetProofNames() }
    func signOutTokenIDs() throws -> [ID16] { try local.signOutTokenIDs() }
    func deleteDeviceItems() throws { try local.deleteDeviceItems() }
}

struct Pair {
    let server: FakeServer
    let ana: TestDevice
    let ben: TestDevice
    let conversation: String
    let sleeps: Sleeps
    let clock: TestClock
    let sleep: @Sendable (TimeInterval) async -> Void
    var pictureWait = ClockHold()

    static let base = URL(string: "https://fake.invalid")!

    /// `requests`: a new DM is a request for Ben until he accepts. `beforeSleep` runs at the start
    /// of every engine wait.
    static func make(
        activate: Bool = true, shared: MessagesSharedFiles? = nil, requests: Bool = false,
        beforeSleep: (@Sendable (TimeInterval) async -> Void)? = nil,
        folder: URL? = nil, configureAna: (@Sendable (inout MessagesEngineConfiguration) -> Void)? = nil,
        configureBen: (@Sendable (inout MessagesEngineConfiguration) -> Void)? = nil
    ) async throws -> Pair {
        let server = FakeServer()
        if requests { await server.setDMRequestsAtCreate(true) }
        let sleeps = Sleeps()
        let clock = TestClock()
        let pictureWait = ClockHold()
        // Waits are recorded and pass on the test clock, so a retry ladder runs in milliseconds.
        let sleep: @Sendable (TimeInterval) async -> Void = { seconds in
            if let beforeSleep {
                await beforeSleep(seconds)
                // A wait cancelled while held moves no time, or it would end the others still held.
                if Task.isCancelled { return }
            }
            sleeps.record(seconds)
            // The same for a card's wait.
            if await pictureWait.wait(), Task.isCancelled { return }
            clock.advance(seconds)
            try? await Task.sleep(for: .milliseconds(5))
        }
        let ana = await TestDevice.make(transport: server, baseURL: base, secret: "x", directory: folder?.appending(path: "ana"), sleep: sleep, now: { clock.now }, shared: shared, configure: configureAna)
        let ben = await TestDevice.make(transport: server, baseURL: base, secret: "x", directory: folder?.appending(path: "ben"), sleep: sleep, now: { clock.now }, configure: configureBen)
        // The test clock stands still while a card waits for its picture's upload. Any engine wait
        // moves the clock by its whole length in 5 ms, so on a loaded Mac the outbox's 60 s wait
        // would end before the upload, and the card would go without its picture. The engines are
        // held weakly: they hold this sleep, so a strong hold would keep every pair alive for the
        // whole run.
        pictureWait.set { [weak anaEngine = ana.engine, weak benEngine = ben.engine] in
            let now = Int64(clock.now)
            for engine in [anaEngine, benEngine].compactMap({ $0 }) where await TestDevice.cardWaitsForItsPicture(engine, now: now) {
                return true
            }
            return false
        }
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        if activate {
            await ana.engine.setActive(true)
            await ben.engine.setActive(true)
            try await eventually("streams") {
                let a = await ana.probe.connection, b = await ben.probe.connection
                return a == .connected && b == .connected
            }
        }
        let friend = try await ana.engine.lookUp(handle: "ben")
        let conversation = try await ana.engine.openConversation(withAccount: friend.id)
        return Pair(server: server, ana: ana, ben: ben, conversation: conversation, sleeps: sleeps, clock: clock, sleep: sleep, pictureWait: pictureWait)
    }

    func dump() async -> String {
        var out = "now=\(clock.now) sleeps=\(sleeps.all.suffix(12)) "
        for (name, d) in [("ana", ana), ("ben", ben)] {
            let store = await d.engine.store
            let rows = (try? await store?.read { db in
                try Row.fetchAll(db, sql: "SELECT kind, state, attempts, last_error, next_attempt_at, created_at FROM outbox").map {
                    "\($0["kind"] as Int64)/\($0["state"] as Int64)/\($0["attempts"] as Int64)/\(($0["last_error"] as String?) ?? "-")/\($0["next_attempt_at"] as Int64)/\($0["created_at"] as Int64)"
                }
            }) ?? []
            out += "\(name): conn=\(await d.probe.connection) outbox=\(rows) texts=\(await d.texts(in: conversation)) "
        }
        return out + "bundles=\(await server.count("POST /v1/bundles"))"
    }

    /// Sets `name` ("ana" or "ben") up again on a new phone without the account key, through Set Up
    /// Again, and returns that phone, active. The old phone is signed out (`device_replaced`), and
    /// the friend sees "identity changed".
    func replaceKey(of name: String) async throws -> TestDevice {
        let sleeps = sleeps, clock = clock
        return try await Self.replaceKey(
            of: name, on: server,
            sleep: { seconds in
                sleeps.record(seconds)
                clock.advance(seconds)
                try? await Task.sleep(for: .milliseconds(5))
            },
            now: { clock.now }
        )
    }

    /// The same for tests that build their own devices on `server`.
    static func replaceKey(
        of name: String, on server: FakeServer,
        sleep: (@Sendable (TimeInterval) async -> Void)? = nil, now: (@Sendable () -> UInt64)? = nil
    ) async throws -> TestDevice {
        let phone = await TestDevice.make(transport: server, baseURL: base, secret: "x", sleep: sleep, now: now)
        try await phone.engine.signInForDevelopment(name: name)
        try await eventually("\(name)'s choice") { await phone.probe.setupStep == .keyMissing }
        try await phone.engine.replaceAccountKey()
        try await eventually("\(name)'s new phone is ready") { await phone.probe.account.isReady }
        await phone.engine.setActive(true)
        return phone
    }

    func stop() async {
        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
        await ana.probe.stop()
        await ben.probe.stop()
    }
}

/// Descriptors without a path are left out, unless `missing` is set.
nonisolated func openFilePaths(missing: String? = nil) -> [String] {
    let limit = getdtablesize()
    guard limit > 0 else { return [] }
    var paths: [String] = []
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))

    for fd in Int32(0)..<limit {
        guard fcntl(fd, F_GETFD) != -1 else { continue }
        let path: String? = buffer.withUnsafeMutableBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return nil }
            base[0] = 0
            guard fcntl(fd, F_GETPATH, base) != -1, base[0] != 0 else { return nil }
            base[ptr.count - 1] = 0
            return String(cString: base)
        }
        if let path {
            paths.append(path)
        } else if let missing {
            paths.append(missing)
        }
    }

    return paths
}
