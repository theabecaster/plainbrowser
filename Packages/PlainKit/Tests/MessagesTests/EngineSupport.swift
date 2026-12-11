import BrowserCore
import Foundation
import PlainSQLite
@testable import Messages
import MessagesCore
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
    private var task: Task<Void, Never>?

    func attach(_ engine: MessagesEngine) {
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
        case .profile(let v): profile = v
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
        case .unsentCount(let v): unsent = v
        case .messagesChanged: changes += 1
        case .typing(let id, let people):
            typing[id] = people.isEmpty ? nil : people.map(\.handle)
            typingEvents.append(people.map(\.handle).joined(separator: ","))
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

    /// No history read or upload, account-data sync (settings, profile, history), profile sync or
    /// snapshot write under way.
    var loopsWorkEnded: Bool {
        !historyReading && !historyFlushing && !historyFlushScheduled && !profileSyncing && !settingsSyncing && !snapshotWriting
            && accountDataSyncs == 0
    }

    /// Nothing started off a path is under way: the loops' own work, the side work
    /// (`sideWorkRunning`), every upload and download, and the publish rounds, read in one step.
    var workEnded: Bool {
        loopsWorkEnded && sideWorkRunning == 0 && uploadTasks.isEmpty && loadTasks.isEmpty && publishPump == nil
    }

    /// Plain closed, in one step: the loops and transfers stopped. Returns their tasks (the
    /// stream, the outbox, every upload and download), taken in the same step, since stopping
    /// them also forgets them; and an enrollment or sign-out under way, which may hold a store
    /// it opened and has not handed over yet.
    func stopForShutDown() -> [Task<Void, Never>] {
        var running = [streamTask, outboxTask, signOutTask, leavingTask].compactMap { $0 }
        running += Array(uploadTasks.values) + Array(loadTasks.values)
        if let enrolling = enrollTask { running.append(Task { _ = try? await enrolling.value }) }
        active = false
        stopLoops()
        return running
    }

    /// Shut down: no loop runs again (a `setActive(true)` that waited for the boot starts them
    /// anew) and nothing started off a path is under way.
    var shutDownEnded: Bool { streamTask == nil && outboxTask == nil && workEnded }

    /// In one step: when nothing is under way, the transfers' wake for a later retry is taken
    /// away too, so nothing can start after it. False while something still runs.
    func disarmIfShutDown() -> Bool {
        guard shutDownEnded else { return false }
        stopTransfers()
        return true
    }
}

/// A thread-safe one-way switch.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// A folder for the store of a phone a test starts again on it. `run` removes it when the test
/// ends, passed or thrown, after it shut every phone made in it (`shutDown`): a failing test
/// never removes a store still in use. A phone that did not shut down cleanly keeps the folder.
final class StoreFolder: @unchecked Sendable {
    let url: URL
    private let lock = NSLock()
    private var devices: [TestDevice] = []

    init(_ prefix: String) {
        url = FileManager.default.temporaryDirectory.appending(path: "\(prefix)-\(UUID().uuidString)")
    }

    /// `d`, whose store is in this folder.
    func add(_ d: TestDevice) -> TestDevice {
        lock.withLock { devices.append(d) }
        return d
    }

    func run(_ body: () async throws -> Void) async throws {
        do { try await body() } catch {
            await remove()
            throw error
        }
        await remove()
    }

    private func remove() async {
        var clean = true
        for d in lock.withLock({ devices }) {
            if !(await d.shutDown()) { clean = false }
        }
        if clean { try? FileManager.default.removeItem(at: url) }
    }
}

/// One person on one device: an engine with its own Keychain, store and probe.
struct TestDevice: Sendable {
    let engine: MessagesEngine
    let probe: Probe
    let secrets: InMemorySecretStore

    static func make(
        transport: any MessagesTransport, baseURL: URL, secret: String?, secrets: InMemorySecretStore = InMemorySecretStore(),
        directory: URL? = nil, sleep: (@Sendable (TimeInterval) async -> Void)? = nil, now: (@Sendable () -> UInt64)? = nil,
        shared: MessagesSharedFiles? = nil, cloud: InMemorySecretStore? = nil, keyWait: TimeInterval = 0.4,
        enrollRetry: TimeInterval? = nil
    ) async -> TestDevice {
        // With `cloud`, the account key lives in a store the person's devices share (iCloud
        // Keychain); everything else stays in `secrets`.
        let store: any SecretStore = cloud.map { SyncedSecretStore(local: secrets, cloud: $0) } ?? secrets
        var config = MessagesEngineConfiguration(
            server: .dev, directory: directory, clientHeader: "ios/1/1", secrets: store, transport: transport, devAuthSecret: secret
        )
        config.accountKeyWait = keyWait
        config.accountKeyPoll = 0.05
        // Tests count requests: setup retries by itself only where a test asks for it.
        config.enrollRetryDelay = enrollRetry
        config.historyUploadDelay = 0.02
        config.baseURL = baseURL
        config.shared = shared
        // Typing's waits poll: a test moves the clock, and the wait ends within a few milliseconds.
        config.typingWait = { _ in try? await Task.sleep(for: .milliseconds(10)) }
        if let sleep { config.sleep = sleep }
        if let now { config.now = now }
        let engine = MessagesEngine(config)
        let probe = Probe()
        await probe.attach(engine)
        return TestDevice(engine: engine, probe: probe, secrets: secrets)
    }

    /// Plain closed, and everything it started ended, in this order: the boot (it opens the
    /// store before the engine holds it); then, in one step, the loops and transfers stopped and
    /// their tasks taken, with an enrollment or sign-out under way (stopping them forgets them);
    /// then those tasks and all the side work they started. `setActive(true)` opens Plain again.
    /// Every step runs even when one before it timed out; a timeout is recorded as an issue and
    /// the result is false.
    @discardableResult
    func close() async -> Bool {
        let engine = engine
        var clean = true
        func step(_ what: String, _ condition: @Sendable () async -> Bool) async {
            do { try await eventually(what, condition) } catch {
                clean = false
                Issue.record(error)
            }
        }
        let booted = Flag()
        Task {
            await engine.boot()
            booted.set()
        }
        await step("the boot to end") { booted.isSet }
        let running = await engine.stopForShutDown()
        // Bounded: a call the server holds must not hang the run.
        let joined = Flag()
        Task {
            for task in running { await task.value }
            joined.set()
        }
        await step("the loops and transfers to end") { joined.isSet }
        // A due-transfers pass that ran meanwhile may have set a wake for a later retry: it is
        // taken away in the same step that finds nothing under way.
        await step("the work under way to end") { await engine.disarmIfShutDown() }
        return clean
    }

    /// Plain closed (`close`) and its store shut, before a test removes the folder the store
    /// lives in (or opens another engine on it). A folder removed under an open store unlinks
    /// files SQLite still uses: the engine's work that is still running then fails with
    /// SQLITE_IOERR_VNODE (6922), logged as "vnode unlinked while in use" and "disk I/O error in
    /// PRAGMA schema_version", and retried by the orphaned engine for the rest of the run, in
    /// whatever test runs then. Call it instead of `setActive(false)`, which forgets the
    /// stream's task. False when a step timed out or the store did not close: the caller keeps
    /// the folder, since a store may still be open in it.
    @discardableResult
    func shutDown() async -> Bool {
        await probe.stop()
        var clean = await close()
        // Its close error, which `MessagesStore.close` drops, decides too: a connection left open
        // keeps the folder.
        if let store = await engine.store {
            do { try store.writer.close() } catch {
                clean = false
                Issue.record(error)
            }
        }
        return clean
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

    static let base = URL(string: "https://fake.invalid")!

    /// `requests`: the server's 2026-12-07 rule, a new DM is a request for Ben until he accepts.
    static func make(activate: Bool = true, shared: MessagesSharedFiles? = nil, requests: Bool = false) async throws -> Pair {
        let server = FakeServer()
        if requests { await server.setDMRequestsAtCreate(true) }
        let sleeps = Sleeps()
        let clock = TestClock()
        // Waits are recorded and pass on the test clock, so a retry ladder runs in milliseconds.
        let sleep: @Sendable (TimeInterval) async -> Void = { seconds in
            sleeps.record(seconds)
            clock.advance(seconds)
            try? await Task.sleep(for: .milliseconds(5))
        }
        let ana = await TestDevice.make(transport: server, baseURL: base, secret: "x", sleep: sleep, now: { clock.now }, shared: shared)
        let ben = await TestDevice.make(transport: server, baseURL: base, secret: "x", sleep: sleep, now: { clock.now })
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
        return Pair(server: server, ana: ana, ben: ben, conversation: conversation, sleeps: sleeps, clock: clock)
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
