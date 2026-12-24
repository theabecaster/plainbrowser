import BrowserCore
import Darwin
import Foundation
import PlainSQLite
@testable import Messages
import MessagesCore
import Synchronization
import Testing

/// Collects what an engine publishes, so a test can wait for a state.
actor Probe {
    private(set) var account = MessagesAccountState.loading
    private(set) var connection = MessagesConnection.offline
    private(set) var conversations: [ConversationSummary] = []
    private(set) var requests: [FriendRequest] = []
    private(set) var friends: [Friend] = []
    private(set) var blocked: Set<String> = []
    private(set) var unsent = 0
    /// The highest unsent count seen: `unsent` 0 with this above 0 is a count that went down to
    /// zero, never the starting zero.
    private(set) var unsentPeak = 0
    /// The unsent count went back to zero after it was above: read in one turn, so no event lands
    /// between the two values.
    var unsentCleared: Bool { unsent == 0 && unsentPeak >= 1 }
    private(set) var changes = 0
    private(set) var profile = MessagesProfile()
    private(set) var photos: [String: ProfilePhotoFile] = [:]
    private(set) var setupStep = MessagesSetupStep.publishing
    /// Every setup step seen, in order.
    private(set) var setupSteps: [MessagesSetupStep] = []
    private(set) var sessionEnd: MessagesSessionEnd?
    /// Who is typing, by conversation: the handles, in the order told.
    private(set) var typing: [String: [String]] = [:]
    /// Every typing event, in order ("<handles joined by ,>").
    private(set) var typingEvents: [String] = []
    /// The profile as it stood when the account first showed as ready.
    private(set) var profileWhenReady: MessagesProfile?
    /// Use Another Device (key-recovery-design §4).
    private(set) var joinAvailability = JoinAvailability.none
    private(set) var joinCode = JoinCodeState.idle
    private(set) var joinCodes: [JoinCodeState] = []
    private(set) var pendingJoins: [PendingJoin] = []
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
        default: break
        }
    }
}

struct TimedOut: Error, CustomStringConvertible {
    let what: String
    var description: String { "timed out waiting for \(what)" }
}

/// Polls until `condition` holds; throws after `seconds`. It returns as soon as the condition
/// holds, so the default is roomy: a full parallel run on a loaded test Mac took more than 10 s
/// for an enrollment or a photo's round trip (2026-12-08).
func eventually(_ what: String, seconds: Double = 30, _ condition: @Sendable () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw TimedOut(what: what)
}

private final class WithinBox<T: Sendable>: Sendable {
    let result = Mutex<Result<T, any Error>?>(nil)
}

/// Runs `operation` in an unstructured `Task` and waits up to `seconds` for its result. On
/// timeout, throws `TimedOut(what: what)` and leaves the stuck task running instead of awaiting it.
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
    /// Plain closed, for a test that needs it so: sign-up starts the loops by itself
    /// (`setHandle`), so `Pair.make(activate: false)` alone leaves both phones connected, sending,
    /// answering with receipts and writing the extensions' snapshot whenever the stream brings
    /// something. Stops the loops and waits until the stream and the outbox have ended, then
    /// until the work they leave behind (a history read or upload, a snapshot write) is done.
    /// With the stream gone nothing new comes in to start more. `setActive(true)` opens Plain
    /// again.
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

    /// No history read or upload, account-data sync (settings, profile, history), profile sync,
    /// connect work (unread counts, receipts) or snapshot write under way.
    var loopsWorkEnded: Bool {
        !historyReading && !historyFlushing && !historyFlushScheduled && !profileSyncing && !settingsSyncing && !snapshotWriting
            && accountDataSyncs == 0 && connectWorks == 0
    }
}

/// A thread-safe one-way switch.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// One person on one device: an engine with its own Keychain, store and probe.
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
        serverTime: ServerTime = ServerTime(),
        signOutFlushWait: TimeInterval = FixedChoices.messagesSignOutFlushWait,
        countdownLabelShortener: (any CountdownLabelShortening)? = nil,
        configure: (@Sendable (inout MessagesEngineConfiguration) -> Void)? = nil
    ) async -> TestDevice {
        // With `cloud`, the account key lives in a store the person's devices share (iCloud
        // Keychain); everything else stays in `secrets`.
        let store: any SecretStore = cloud.map { SyncedSecretStore(local: secrets, cloud: $0) } ?? secrets
        var config = MessagesEngineConfiguration(
            server: .dev, directory: directory, clientHeader: "ios/1/1", secrets: store, transport: transport, devAuthSecret: secret,
            serverTime: serverTime
        )
        config.accountKeyWait = keyWait
        config.accountKeyPoll = 0.05
        // Tests count requests: setup retries by itself only where a test asks for it.
        config.enrollRetryDelay = enrollRetry
        config.historyUploadDelay = 0.02
        config.signOutFlushWait = signOutFlushWait
        config.baseURL = baseURL
        config.shared = shared
        config.countdownLabelShortener = countdownLabelShortener
        // Typing's waits poll: a test moves the clock, and the wait ends within a few milliseconds.
        config.typingWait = { _ in try? await Task.sleep(for: .milliseconds(10)) }
        if let sleep { config.sleep = sleep }
        if let revocationSleep { config.revocationSleep = revocationSleep }
        if let now { config.now = now }
        configure?(&config)
        let engine = MessagesEngine(config)
        // Before anything boots it: the store of an enrolled phone opens only once this returns.
        if let bootHold { await engine.setBootHold(bootHold) }
        let probe = Probe()
        await probe.attach(engine)
        return TestDevice(engine: engine, probe: probe, secrets: secrets)
    }

    /// Signs in, takes a handle and waits until the device is enrolled.
    func signUp(name: String, handle: String) async throws {
        try await engine.signInForDevelopment(name: name)
        try await eventually("the handle step") { if case .needsHandle = await probe.account { true } else { false } }
        try await engine.setHandle(handle)
        try await eventually("enrollment") { await probe.account.isReady }
    }

    var accountID: String {
        get async { await probe.account.account?.id ?? "" }
    }

    /// Accepts the request a DM someone else made arrives as (add-friends-redesign §3.2), once
    /// it has arrived.
    func acceptRequest(_ conversation: String) async throws {
        try await eventually("the request arrives") { await probe.requests.contains { $0.id == conversation && $0.direction == .incoming } }
        try await engine.accept(requestID: conversation)
    }

    /// A card of this device waits for its picture's upload: its outbox row is held, never tried
    /// yet, until the wait `FixedChoices.messagesCardUploadWait` set ends (or the upload's end
    /// makes it due at once). A row that failed a try (`attempts` > 0) waits out a retry instead.
    static func cardWaitsForItsPicture(_ engine: MessagesEngine, now: Int64) async -> Bool {
        // Asked from any engine's wait: read outside that engine's session binding, or the other
        // engine's store reads as none (`MessagesEngine.scope`).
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
        // A key change row is this device's own line, not a message (KeyChangeRowTests reads it).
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

    /// What people wrote, without this device's own lines: a group's notices ("Ana created the
    /// group", a rename, an add) are lines like a key change row, not messages.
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
    /// "Ana's identity changed." / "You accepted Ana's new key.": this device's own line.
    var isKeyChangeRow: Bool { if case .notice(.keyChanged) = content { true } else { false } }

    /// The key change row's state, nil for any other item.
    var keyChange: MessageItem.KeyChange? { if case .notice(.keyChanged(let change)) = content { change } else { nil } }
}

/// iCloud Keychain held several account keys where a test reads the one it expects.
struct SeveralAccountKeys: Error { let count: Int }

extension SecretStore {
    /// The account key iCloud Keychain holds (tests): nil when none, an error when several, so a
    /// test that reads "the" key never picks one of many by chance.
    func accountKey(_ account: ID16) throws -> AccountKey? {
        let keys = try accountKeys(account)
        guard keys.count <= 1 else { throw SeveralAccountKeys(count: keys.count) }
        return keys.first
    }
}

/// A device's Keychain under iCloud Keychain: the account key, the one item that syncs, is in
/// `cloud`, which the person's devices share; the rest is this device's own.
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

/// Two people on the scripted server, signed up, with an accepted DM between them.
struct Pair {
    let server: FakeServer
    let ana: TestDevice
    let ben: TestDevice
    let conversation: String
    let sleeps: Sleeps
    let clock: TestClock
    let sleep: @Sendable (TimeInterval) async -> Void
    /// Holds the engines' waits while a card waits for its picture's upload (`make`).
    var pictureWait = ClockHold()

    static let base = URL(string: "https://fake.invalid")!

    /// `requests`: the server's 2026-12-07 rule, a new DM is a request for Ben until he accepts.
    /// `beforeSleep`: runs at the start of every engine wait (a test holds one wait there).
    static func make(
        activate: Bool = true, shared: MessagesSharedFiles? = nil, requests: Bool = false,
        beforeSleep: (@Sendable (TimeInterval) async -> Void)? = nil
    ) async throws -> Pair {
        let server = FakeServer()
        if requests { await server.setDMRequestsAtCreate(true) }
        let sleeps = Sleeps()
        let clock = TestClock()
        let pictureWait = ClockHold()
        // Waits are recorded and pass on the test clock, so a retry ladder runs in milliseconds.
        let sleep: @Sendable (TimeInterval) async -> Void = { seconds in
            if let beforeSleep { await beforeSleep(seconds) }
            sleeps.record(seconds)
            // A wait cancelled while held moves no time: its end would pass a card's wait still
            // held (a replaced retry's wake, say).
            if await pictureWait.wait(), Task.isCancelled { return }
            clock.advance(seconds)
            try? await Task.sleep(for: .milliseconds(5))
        }
        let ana = await TestDevice.make(transport: server, baseURL: base, secret: "x", sleep: sleep, now: { clock.now }, shared: shared)
        let ben = await TestDevice.make(transport: server, baseURL: base, secret: "x", sleep: sleep, now: { clock.now })
        // A card waits up to `FixedChoices.messagesCardUploadWait` (60 s) for its picture's upload,
        // then goes without it. On the test clock any engine wait moves time by its whole length
        // in 5 ms, so on a loaded Mac the outbox's own 60 s wait ended before an upload that was
        // still running, and the card went without its picture (PendingRequestSendTests and
        // ShareSendTests, "timed out waiting for Ben's card picture", 2026-12-10 to 12-16). The
        // test clock stands still while a card waits for its picture, as a real minute would
        // while an upload takes milliseconds.
        // The engines are held weakly: the engines hold this sleep, so a strong hold would keep
        // every pair's engines and stores alive for the whole run.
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

    /// What a stalled test needs to see.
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

    /// For trust tests (review B4, package 3): `name` ("ana" or "ben") sets Messages up again on a
    /// new phone without the account key, the live way (protocol §6 "Asking first"): the phone
    /// waits, reaches the choice, picks Set Up Again, and the server takes the new key. The old
    /// phone is signed out (`device_replaced`). Returns the new phone, active; the friend then
    /// sees "identity changed" and can Accept.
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

    /// The same live replace path for tests that build their own devices on `server` (the trust
    /// end-to-end test): a new phone without the account key, Set Up Again, active.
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

/// The paths of this process's open file descriptors (descriptors without a path are omitted unless `missing` is set).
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
