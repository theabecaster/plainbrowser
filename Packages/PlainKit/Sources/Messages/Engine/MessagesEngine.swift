import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite
import os

/// What the live engine is built from. Every outside thing is a seam, so tests script them.
struct MessagesEngineConfiguration: Sendable {
    var server: FixedChoices.MessagesServer
    /// Tests point the engine at a local server; nil is the server's own host.
    var baseURL: URL?
    /// Where this server's files live (`Application Support/<storeName>`); nil keeps everything
    /// in memory (tests).
    var directory: URL?
    /// `Plain-Client`: `ios/<CFBundleVersion>/<protocol version>`.
    var clientHeader: String
    var secrets: any SecretStore
    var transport: any MessagesTransport
    /// The App Group's files the extensions read (the session file, the trust snapshot), and
    /// the Darwin notification posted after each snapshot write. Nil: no extensions (tests).
    var shared: MessagesSharedFiles?
    var trustNotification: String?
    /// The dev server's sign-in secret, in Debug builds and tests only.
    var devAuthSecret: String?
    /// Unix milliseconds.
    var now: @Sendable () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) }
    /// Waits; tests make it instant.
    var sleep: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    /// A value in 0..<1 for jitter; tests fix it.
    var random: @Sendable () -> Double = { Double.random(in: 0..<1) }
}

/// What the device remembers about its session, beside the token (which is in the Keychain).
/// A small file, so the signed-out state costs no database (storage S4.4).
struct StoredSession: Codable, Sendable, Equatable {
    var accountID: String
    var handle: String?
    var memberNumber: Int
    var createdAtMs: UInt64
    var method: String
    /// This device's id once enrollment has been sent; its keys are in the Keychain by then.
    var deviceID: String?
    /// The enrollment request's idempotency key, kept until the server's answer is known.
    var enrollmentKey: String?
    var enrolled = false
    var banned = false
    var bannedRule: Int?
    /// The session ended on the server: "Sign in again to get messages."
    var invalid = false
    var profileName = ""
    // The account's own profile (protocol §9A). Optional, so session files written before
    // these fields still read.
    /// The server's revision this device's profile was last read from or written as; nil before
    /// the first read.
    var profileRevision: UInt64?
    /// A name or photo this device holds that the server has not taken yet.
    var profilePending: ProfilePending?
    /// Nothing readable on the server and nothing here: ask for the name once.
    var profileAsk: Bool?
}

/// Why a profile waits for the server (protocol §9A "Writing").
enum ProfilePending: String, Codable, Sendable {
    /// The person saved it: written on top of whatever the server has (last writer wins).
    case saved
    /// Kept without a save (Apple's name for a new account, a name from before §9A): it never
    /// replaces a profile the server has.
    case kept
}

/// Messages' engine: the store, the network client and the sync loops behind `MessagesService`
/// (plan §8, "The app"). One actor: every change to the engine's state is serialized here, the
/// database work runs on the SQLite layer's queues and the network on URLSession's.
actor MessagesEngine: MessagesBackend {
    static let log = Logger(subsystem: "dev.abrahamgonzalez.plainbrowser", category: "messages")

    let config: MessagesEngineConfiguration
    let api: MessagesAPI
    nonisolated let apiBaseURL: URL
    nonisolated let clientHeader: String

    var session: StoredSession?
    var token: String?
    var store: MessagesStore?
    var deviceKey: DeviceKey?
    var own: OwnIdentity?

    // Protocol state, cached from the store.
    var trust: [ID16: ContactTrust] = [:]
    var chains: [ID16: MembershipChain] = [:]
    /// The prekeys last fetched for an account's devices, and when.
    var offered: [ID16: (at: UInt64, devices: [ID16: AudiencePlanner.Offered])] = [:]

    // Loops.
    var booted = false
    var active = false
    var streamTask: Task<Void, Never>?
    var outboxTask: Task<Void, Never>?
    var outboxWake: AsyncStream<Void>.Continuation?
    var visibleTask: Task<Void, Never>?
    var visibleConversation: ID16?
    var connection: MessagesConnection = .offline
    var pushToken: (token: Data, sandbox: Bool)?
    /// The trust generation of the last snapshot written for the extensions.
    var snapshotGeneration: Int64 = -1
    /// The queue batch being processed; the next waits for it.
    var processGate: Task<Void, Never>?
    /// Delivered receipts waiting for the end of a queue batch: (conversation, sender) to client ids.
    var pendingDelivered: [ID16: [ID16: [ID16]]] = [:]

    // Share profile.
    var liveCodes: [(n: String, issued: ContinuousClock.Instant)] = []
    var scanContinuations: [UUID: AsyncStream<CodeScan>.Continuation] = [:]

    // The profile's photo, read once from its file (`MessagesEngine+Profile`).
    var profilePhoto: Data?
    var profilePhotoLoaded = false
    var profileSyncing = false
    /// Counts the person's saves, so a write or read that was out during one never settles it.
    var profileEdits = 0

    // Account data (docs/messages-account-data.md): the keys, the settings record as last
    // applied, and the loops that keep the settings and the history log in step.
    var dataKeys: AccountData.Keys?
    var lastSettings: [String: Any]?
    var settingsSyncing = false
    var settingsAgain = false
    var historyFlushing = false
    var historyFlushAgain = false
    var historyReading = false
    var historyReadAgain = false

    // Sign-in and enrollment in progress.
    var signupTicket: String?
    var passkeyPurposes: [String: AuthPurpose] = [:]
    var pendingPrekeys: [SignedPrekey] = []
    /// The last share-profile check, held until its `add` (share-profile §3 "Staging").
    var staged: [String: StagedCheck] = [:]

    private var continuations: [UUID: AsyncStream<MessagesBackendEvent>.Continuation] = [:]

    init(_ config: MessagesEngineConfiguration) {
        self.config = config
        apiBaseURL = config.baseURL ?? config.server.apiBaseURL
        clientHeader = config.clientHeader
        api = MessagesAPI(baseURL: config.baseURL ?? config.server.apiBaseURL, clientHeader: config.clientHeader, transport: config.transport)
    }

    var nowMs: UInt64 { config.now() }

    // MARK: Events

    nonisolated func events() -> AsyncStream<MessagesBackendEvent> {
        AsyncStream { continuation in
            let key = UUID()
            continuation.onTermination = { _ in Task { await self.removeContinuation(key) } }
            Task { await self.addContinuation(key, continuation) }
        }
    }

    private func addContinuation(_ key: UUID, _ continuation: AsyncStream<MessagesBackendEvent>.Continuation) async {
        continuations[key] = continuation
        await boot()
        continuation.yield(.account(accountState))
        continuation.yield(.connection(connection))
        continuation.yield(.signInMethod(session.flatMap { SignInMethod(rawValue: $0.method) }))
        continuation.yield(.profile(currentProfile))
        continuation.yield(.bannedRule(session?.bannedRule))
        await publishAll()
    }

    private func removeContinuation(_ key: UUID) { continuations[key] = nil }

    func emit(_ event: MessagesBackendEvent) {
        for c in continuations.values { c.yield(event) }
    }

    var accountState: MessagesAccountState {
        guard booted else { return .loading }
        guard let session else { return .signedOut }
        if session.banned { return .banned }
        if session.invalid || token == nil { return .signInAgain }
        let account = MessagesAccount(
            id: session.accountID, handle: session.handle, memberNumber: session.memberNumber,
            createdAt: Date(timeIntervalSince1970: Double(session.createdAtMs) / 1000)
        )
        if session.handle == nil { return .needsHandle(account) }
        return session.enrolled && store != nil ? .ready(account) : .settingUp(account)
    }

    func emitAccount() {
        emit(.account(accountState))
        emit(.signInMethod(session.flatMap { SignInMethod(rawValue: $0.method) }))
        emit(.bannedRule(session?.bannedRule))
    }

    func setConnection(_ value: MessagesConnection) {
        guard connection != value else { return }
        connection = value
        emit(.connection(value))
    }

    // MARK: Session file and boot

    private var sessionURL: URL? { config.directory?.appending(path: "session.json") }
    /// Tests without a folder keep the session here.
    private var memorySession: Data?

    func saveSession() {
        guard let session else {
            memorySession = nil
            if let sessionURL { try? FileManager.default.removeItem(at: sessionURL) }
            return
        }
        guard let data = try? JSONEncoder().encode(session) else { return }
        memorySession = data
        guard let sessionURL, let directory = config.directory else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: sessionURL, options: [.atomic])
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: sessionURL.path
        )
        #endif
    }

    /// Reads the session, the token and the keys. No network, no database unless signed in and
    /// enrolled. Runs once, on the first subscriber (never at launch: the service is made after
    /// the first frame).
    func boot() async {
        guard !booted else { return }
        booted = true
        let data = sessionURL.flatMap { try? Data(contentsOf: $0) } ?? memorySession
        session = data.flatMap { try? JSONDecoder().decode(StoredSession.self, from: $0) }
        guard session != nil else { return }
        token = (try? config.secrets.read(.session)).flatMap { $0 }.map { Base64URL.encode($0) }
        if token == nil { session?.invalid = true }
        if session?.enrolled == true { await openEnrolledStore() }
    }

    /// Opens the store of an enrolled device and checks that it belongs to the keys in the
    /// Keychain (storage S11 "At every open"). A store without its keys cannot be used: the
    /// device enrolls again as a new device.
    private func openEnrolledStore() async {
        guard let session, let account = ID16(uuidString: session.accountID),
              let device = session.deviceID.flatMap(ID16.init(uuidString:)),
              let key = try? config.secrets.deviceKey()
        else {
            self.session?.enrolled = false
            return
        }
        do {
            let store = try openStore()
            let hash = try await store.read { db in try Data.fetchOne(db, sql: "SELECT device_key_hash FROM account WHERE id = 1") }
            guard hash == Crypto.sha256(key.publicKey.raw).raw else {
                Self.log.error("store does not match the device key; enrolling again")
                store.close()
                removeStoreFiles()
                self.session?.enrolled = false
                saveSession()
                return
            }
            self.store = store
            deviceKey = key
            own = OwnIdentity(account: account, device: device, handle: session.handle)
            writeSessionFile(signedIn: true)
        } catch {
            Self.log.error("store open failed: \(String(describing: error), privacy: .public)")
            self.session?.enrolled = false
        }
    }

    func openStore() throws -> MessagesStore {
        if let directory = config.directory { return try MessagesStore.open(directory: directory) }
        return try MessagesStore.inMemory()
    }

    func removeStoreFiles() {
        guard let directory = config.directory else { return }
        for name in ["messages.sqlite", "messages.sqlite-wal", "messages.sqlite-shm", "Attachments"] {
            try? FileManager.default.removeItem(at: directory.appending(path: name))
        }
    }

    // MARK: Lifecycle

    func setActive(_ value: Bool) async {
        await boot()
        active = value
        if value {
            await resume()
        } else {
            streamTask?.cancel()
            streamTask = nil
            visibleTask?.cancel()
            visibleTask = nil
            setConnection(.offline)
        }
    }

    /// Continues whatever the account's state needs: enrollment, then the loops.
    func resume() async {
        guard active, let session, !session.invalid, !session.banned, token != nil, session.handle != nil else { return }
        if !session.enrolled || store == nil {
            do { try await enroll() } catch {
                Self.log.error("enroll failed: \(String(describing: error), privacy: .public)")
                handleSessionError(error)
                return
            }
        }
        // A save the server has not taken, or a device that never read its account's profile
        // (signed in before §9A): one try per start, beside the loops.
        if self.session?.profilePending != nil || self.session?.profileRevision == nil {
            Task { await self.syncProfile() }
        }
        // The account's settings, and history this device holds that the log does not have yet
        // (docs/messages-account-data.md): once per start, beside the loops.
        Task {
            await self.syncSettings()
            await self.flushHistory()
        }
        startLoops()
    }

    /// 401 `session_invalid`, 426 and a ban change the account state, whichever call met them
    /// (api §14).
    func handleSessionError(_ error: any Error) {
        guard let error = error as? APIError, let code = error.code else { return }
        switch code {
        case "session_invalid":
            guard session != nil, session?.invalid != true else { return }
            session?.invalid = true
            // The token is deleted only if it is still the one that failed (auth §7.3); a single
            // process holds one token, so it is.
            try? config.secrets.delete(.session)
            token = nil
            saveSession()
            stopLoops()
            emitAccount()
        case "account_banned":
            guard session?.banned != true else { return }
            session?.banned = true
            saveSession()
            stopLoops()
            emitAccount()
            Task { _ = try? await self.banRule() }
        case "upgrade_required":
            stopLoops()
            emit(.account(.updateRequired))
        default: break
        }
    }

    func stopLoops() {
        streamTask?.cancel()
        streamTask = nil
        outboxTask?.cancel()
        outboxTask = nil
        outboxWake?.finish()
        outboxWake = nil
        visibleTask?.cancel()
        visibleTask = nil
        setConnection(.offline)
    }

    /// The error a seam method throws, after the session-wide effects.
    func surfaced(_ error: any Error) -> MessagesError {
        handleSessionError(error)
        if let e = error as? MessagesError { return e }
        if let e = error as? APIError { return e.public_ }
        return .server(code: "internal")
    }

    /// Runs one authorized call; a session-wide failure changes the account state.
    func authed<T: Sendable>(_ body: @Sendable (String) async throws(APIError) -> T) async throws(APIError) -> T {
        guard let token else { throw .http(status: 401, code: "session_invalid", body: Data(), retryAfter: nil) }
        do { return try await body(token) } catch {
            // An answer for a session this device no longer holds says nothing about the
            // current one: it is reported as no answer.
            guard self.token == token else { throw .transport }
            handleSessionError(error)
            throw error
        }
    }

    nonisolated func authorizedData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let token = await boundToken() else { throw MessagesError.notSignedIn }
        var request = request
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue(clientHeader, forHTTPHeaderField: "Plain-Client")
        let data: Data, response: HTTPURLResponse
        do { (data, response) = try await config.transport.data(for: request) } catch { throw MessagesError.offline }
        if response.statusCode == 401 || response.statusCode == 403 || response.statusCode == 426 {
            await handleSessionError(MessagesAPI.error(status: response.statusCode, data: data, response: response))
        }
        return (data, response)
    }

    private func boundToken() async -> String? {
        await boot()
        guard let session, session.enrolled, !session.invalid else { return nil }
        return token
    }
}
