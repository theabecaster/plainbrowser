import BrowserCore
import Foundation
import MessagesCore
import PerfSignposts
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
    /// How long setup waits for the account key from iCloud Keychain, and how often it looks
    /// (`FixedChoices`); tests shorten them.
    var accountKeyWait: TimeInterval = FixedChoices.messagesAccountKeyWait
    var accountKeyPoll: TimeInterval = FixedChoices.messagesAccountKeyPoll
    /// How long setup rests after the server could not be reached before it tries again by
    /// itself (`FixedChoices`); nil never retries (tests that count requests).
    var enrollRetryDelay: TimeInterval? = FixedChoices.messagesEnrollRetryDelay
    /// How long accepted records wait before they go up to the history log (`FixedChoices`);
    /// tests shorten it.
    var historyUploadDelay: TimeInterval = FixedChoices.messagesHistoryUploadDelay
    /// How long a left session's engine waits for its own tasks (`finishLeaving`); tests that
    /// hold a task on purpose wait longer.
    var signOutTaskWait: TimeInterval = FixedChoices.messagesSignOutTaskWait
    /// Typing's own waits (a signal's gap, a bubble's end): real time, apart from `sleep`, whose
    /// test double jumps the clock. Tests make it a short poll and move the clock themselves.
    var typingWait: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
}

/// A signed prekey an enrollment sent, kept until the answer is known: when the answer was lost
/// and the server took it, these are the device's prekeys (review M13).
struct SavedPrekey: Codable, Sendable, Equatable {
    var pk: Data
    var sig: Data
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
    /// Why the server ended the session, when it said (auth §7.6): the Sign In Again line.
    var ended: MessagesSessionEnd?
    /// The prekeys of the enrollment request in flight (`enrollmentKey`).
    var enrollmentPrekeys: [SavedPrekey]?
    /// This phone asked the person what to do without the account key (`.keyMissing`). The ask
    /// stays across returns to Plain and launches: the short wait before it never runs twice for
    /// one sign-in (docs/research/new-device-keys.md §3.1).
    var keyAsked: Bool?
    /// The folder under `<root>/Stores/` that holds this session's store and its files
    /// (`MessagesEngine.storeFolder`); nil before its store was made, and for a session written
    /// by a build that kept the store at the root (moved at the next start, `moveLegacyStore`).
    var store: String?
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
actor MessagesEngine {
    static let log = Logger(subsystem: "dev.abrahamgonzalez.plainbrowser", category: "messages")

    /// Logs a failure at `site` (a constant such as "messages.prekeyUpkeep") with only its kind and
    /// code in public: a database error's text can carry a row's content, so its description is
    /// private. A database error goes through `WriteFailures`, the one point for failed writes.
    nonisolated static func logFailure(_ site: StaticString, _ error: any Error) {
        if error is DatabaseError {
            WriteFailures.note(site, error)
            return
        }
        let kind: String
        switch error {
        case APIError.transport: kind = "no answer"
        case APIError.http(let status, let code, _, _):
            kind = "http \(status) \(publicCode(code))"
        default:
            let e = error as NSError
            kind = "\(e.domain) \(e.code)"
        }
        log.error("\(site, privacy: .public) failed: \(kind, privacy: .public) \(String(describing: error), privacy: .private)")
    }

    /// A server error code fit for a public log: the server's own short constant (`[a-z0-9_]`, at
    /// most 40 bytes), else "?". Anything else the server sent may echo what was asked.
    nonisolated static func publicCode(_ code: String?) -> String {
        guard let code, !code.isEmpty, code.utf8.count <= 40,
              code.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) || $0 == "_" || ("0"..."9").contains($0) })
        else { return "?" }
        return code
    }

    let config: MessagesEngineConfiguration
    let api: MessagesAPI
    nonisolated let apiBaseURL: URL
    nonisolated let clientHeader: String

    var session: StoredSession?
    var token: String?
    /// Tests: the session file's writes fail (a full disk), so what must survive one is checked.
    var sessionFileWriteFails = false
    func setSessionFileWriteFails(_ value: Bool) { sessionFileWriteFails = value }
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
    private var bootTask: Task<Void, Never>?
    var active = false
    var streamTask: Task<Void, Never>?
    /// Which `runStream` owns `streamTask`: a cancelled run that ends after a new one started
    /// never clears the new one's handle or its connection state (review round 2, minor).
    var streamRun = 0
    var outboxTask: Task<Void, Never>?
    var outboxWake: AsyncStream<Void>.Continuation?
    /// A run of `flushReports` is under way: a reconnect does not start a second.
    var flushingReports = false
    /// Reports being posted now, by id: the sheet's send and a flush never post the same one.
    var reportsInFlight: Set<ID16> = []
    var visibleTask: Task<Void, Never>?
    var visibleConversation: ID16?
    var connection: MessagesConnection = .offline
    var pushToken: (token: Data, sandbox: Bool)?
    /// What the last snapshot written for the extensions was made from (its trust generation,
    /// the conversations' order, the blocks); nil writes the next one whatever it holds.
    var snapshotInputs: SnapshotInputs?
    /// A snapshot write is under way; another asked meanwhile runs once it ends, so an older
    /// read never lands after a newer one.
    var snapshotWriting = false
    var snapshotAgain = false
    /// A forced write is owed: the write after the one under way writes whatever it holds.
    var snapshotForced = false
    /// The queue batch being processed; the next waits for it.
    /// Waits for it to end (a wait on its task, which `spawn` registered).
    var processGate: (@Sendable () async -> Void)?
    /// Delivered receipts waiting for the end of a queue batch: (conversation, sender) to client ids.
    var pendingDelivered: [ID16: [ID16: [ID16]]] = [:]
    /// Read receipts for messages that landed in the conversation on screen, flushed with the
    /// delivered ones: (conversation, sender) to client ids (review N2).
    var pendingRead: [ID16: [ID16: [ReadTarget]]] = [:]
    /// One outbox drain at a time: the active loop's and a background send's never interleave.
    var draining = false
    var drainAgain = false
    /// A send's answer could not be stored: the outbox rests for `messagesWriteRetryDelay`
    /// before it looks again, for every caller (the active loop and a background send alike), so
    /// the same item is never posted again and again while writes fail.
    var outboxResting = false
    /// The push token and environment the server last confirmed; nil until it does, so a failed
    /// upload is tried again on the next connect.
    var pushSentKey: String?

    // Photos, videos and files (`MessagesEngine+Media`).
    /// Uploads running, by message row; downloads running, by attachment row.
    var uploadTasks: [Int64: Task<Void, Never>] = [:]
    var loadTasks: [Int64: Task<Void, Never>] = [:]
    /// Messages whose card picture is being fetched now (`downloadCardImage`), so a resume never
    /// fetches one twice.
    var cardImageLoads: Set<Int64> = []
    /// Attachment rows waiting for a download slot, in order (S12.3: at most 3 at once).
    var loadQueue: [Int64] = []
    /// The next retry's wake, when one is set.
    var transferWake: Task<Void, Never>?
    var transferWakeAt: UInt64 = .max
    /// The last fraction sent for each message, so progress is sent only when it moves.
    var transferShown: [String: Double] = [:]
    /// Messages whose picked files are being copied in: their uploads wait for the copy.
    var copyingMessages: Set<Int64> = []
    /// Sends between their first write and their copy's registration (the write suspends): the
    /// removal sweep keeps its records while any is in flight (security round 3).
    var copiesStarting = 0
    /// Rows a previous run left mid-transfer were reset (once a launch).
    var transfersRecovered = false
    /// An in-memory store's files (tests, previews): a folder of this engine's own, removed with it.
    nonisolated let scratchFolder = FileManager.default.temporaryDirectory.appending(path: "plain-messages-\(UUID().uuidString)")

    // Share profile.
    var liveCodes: [(n: String, issued: ContinuousClock.Instant)] = []
    /// People Nearby's meet codes for this phone's published ids: recognized, never consumed
    /// (several people nearby may add the same phone).
    var nearbyCodes: [(n: String, issued: ContinuousClock.Instant)] = []
    /// The phone's listeners and what its engines share (`OwnedMessagesEngine`): scans and
    /// accepts go to `phone.scans` and `phone.accepts`, heard only while this engine is current.
    nonisolated let phone: PhoneShared
    /// Shut when this engine's session is left (`leave`): from then on it writes nothing outside
    /// its own store folder (`EngineFence`).
    nonisolated let fence: EngineFence
    /// The wrapper that made this engine, for a leave that starts inside it (`leaveNow`).
    nonisolated let host: HostLink
    /// The line a fresh engine shows at once: why the session before it ended (an account
    /// deleted elsewhere).
    private let startNotice: MessagesSessionEnd?

    // The profile's photo, read once from its file (`MessagesEngine+Profile`).
    var profilePhoto: Data?
    var profilePhotoLoaded = false
    var profileSyncing = false
    /// `syncAccountData` passes under way (tests wait for them to end: `closeForTest`).
    var accountDataSyncs = 0
    /// Every task this engine starts, registered as it starts (`spawn`): the one owner that
    /// `close` and Sign Out end them through.
    nonisolated let tasks = EngineTasks()
    /// A read asked for while one was running: it runs again after (a `profile` event).
    var profileAgain = false
    /// When the profile was last read from the server.
    var profileReadAt: UInt64?
    /// Counts the person's saves, so a write or read that was out during one never settles it.
    var profileEdits = 0
    // Profile photos to and from friends (`MessagesEngine+Photos`).
    /// Conversations whose profile waits for its photo's upload, in order; one worker at a time.
    var photoUploadQueue: [ID16] = []
    /// Of those, the ones a message of this account's goes with (`sendProfileIfNeeded`).
    var photoUploadsWithMessage: Set<ID16> = []
    var photoUploading = false
    /// Friends' photos being fetched now, by attachment id.
    var photoFetches: Set<ID16> = []
    /// Groups whose photo this device is sending again right now (`repeatGroupPhoto`).
    var groupPhotoRepeats: Set<String> = []
    /// This device's changes to a group's photo or name that are waited on right now
    /// (`groupChangeLanded`), and the ones of them the server refused.
    var groupChangesWaiting: Set<ID16> = []
    var groupChangesRefused: Set<ID16> = []
    /// Attachments this device uploaded for a group's photo, with the picture each was uploaded
    /// as: only these are taken from this device's own file when their change comes back
    /// (another member's ref is downloaded and opened, so a ref that does not hold the picture
    /// is never kept). An entry leaves when its change lands, is refused, or was never queued.
    var groupPhotoUploads: [ID16: Bytes32] = [:]
    /// `publishAll` (its pump): the number of the newest call, the newest call a finished round
    /// covered, the task running rounds, and the calls waiting with the number each waits for.
    var publishRequested: UInt64 = 0
    var publishCovered: UInt64 = 0
    var publishPump: Task<Void, Never>?
    var publishWaiters: [(target: UInt64, done: Waiter)] = []
    /// Tests only: called in each round of `publishAll` before its read (false: the read fails)
    /// and between its read and its lists going out.
    var publishHook: (@Sendable (PublishStage) async -> Bool)?
    func setPublishHook(_ hook: (@Sendable (PublishStage) async -> Bool)?) { publishHook = hook }
    /// Tests only: called in a sweep between its read of what names the files and its removals.
    var sweepHook: (@Sendable () async -> Void)?
    func setSweepHook(_ hook: (@Sendable () async -> Void)?) { sweepHook = hook }
    /// The photos last published to the interface, by account id.
    var photosPublished: [String: ProfilePhotoFile]?
    /// When the last pass over expiring and owed photos ran.
    var photoCheckAt: UInt64?

    // Account data (docs/messages-account-data.md): the keys, the settings record as last
    // applied, and the loops that keep the settings and the history log in step.
    var dataKeys: AccountData.Keys?
    var lastSettings: [String: Any]?
    /// Settings trust entries already compared with this device's pin (`reconcileTrust`), by
    /// account, key and pinned key.
    var trustReconciled: Set<String> = []
    var settingsSyncing = false
    var settingsAgain = false
    var historyFlushing = false
    var historyFlushAgain = false
    /// Flush passes started, and the calls waiting for a pass to end (`flushHistory`).
    var historyFlushPasses: UInt64 = 0
    var historyFlushWaiters: [(pass: UInt64, done: Waiter)] = []
    var historyReading = false
    var historyReadAgain = false
    /// Read passes started, and the calls waiting for a pass to end (`readHistory`).
    var historyReadPasses: UInt64 = 0
    var historyReadWaiters: [(pass: UInt64, done: Waiter)] = []
    /// An upload waits out `historyUploadDelay`; batches meanwhile join it.
    var historyFlushScheduled = false
    /// Senders whose device lists one history pass already fetched again (review N7).
    var historyRefreshed: Set<ID16> = []

    // Sign-in and enrollment in progress.
    /// Moves on with every sign-in and every erase: work begun under an older value stops
    /// before it writes (a Sign Out during setup stays signed out).
    var sessionEpoch = 0
    /// The one enrollment running; a second resume waits for it instead of starting another.
    var enrollTask: Task<Void, any Error>?
    var setupStep: MessagesSetupStep = .publishing
    /// The account key the server's list is signed by and this phone lacks, while it asks: what
    /// the watch below looks for in the Keychain.
    var keyWanted: (account: ID16, key: Bytes32)?
    /// Looks for `keyWanted` for as long as the ask is on screen, so a key that iCloud Keychain
    /// brings late finishes setup by itself (docs/research/new-device-keys.md §3.1).
    var keyWatch: Task<Void, Never>?
    /// The next try of a setup the network stopped (`scheduleEnrollRetry`).
    var enrollRetry: Task<Void, Never>?
    /// Why the session ended (`MessagesSessionEnd`), until read or signed in again. Kept here
    /// too because an account deleted elsewhere leaves no session to keep it in.
    var endNotice: MessagesSessionEnd?
    /// The server refused this build (426): it stays so until Plain is updated (a new process).
    var updateRequired = false
    /// Delete Account is running on this phone.
    var deletingAccount = false
    /// Counts block changes (Block, Unblock, a `block` row): a block list read meanwhile is read
    /// again (`syncBlocks`).
    var blockChanges = 0
    /// Block or Unblock calls under way: a list read during one may be older than its change.
    var blocksInFlight = 0
    /// The pass over pending sign-outs in progress: passes run one after another, and an
    /// enrollment waits for it (a reinstall's old entry must read as signed out first).
    var signOutTask: Task<Void, Never>?
    /// This engine's session was left (`leave`): it shows nothing more, posts nothing more, and
    /// its fence is shut. A fresh engine holds the next session.
    var signingOut = false
    /// Events that would show the account are held back (`emit`): set at the leave, for good.
    var hidingAccount = false
    /// The prekey upkeep is running: one at a time (a second would take the first's new keys
    /// for orphans).
    var prekeyUpkeep = false
    /// "Sign in again" that reached another account: held until the person confirms (M10).
    var pendingSwitch: (signedIn: AuthWire.SignedIn, method: SignInMethod)?
    var signupTicket: String?
    var passkeyPurposes: [String: AuthPurpose] = [:]
    /// The last share-profile check, held until its `add` (share-profile §3 "Staging").
    var staged: [String: StagedCheck] = [:]
    /// Conversations whose `request_accepted` row landed while `createDM` asked the server about
    /// them: the accept wins over the "Requested" mark that the answer would set.
    var acceptsWhileCreating: Set<ID16> = []
    /// DMs whose `request_accepted` came while one of their items was being sent: a
    /// `request_pending` that answer gets was given before the accept, so the item goes again at
    /// once instead of waiting for an accept that already came (owner 2026-12-07: messages to
    /// Gabriela stopped going).
    var acceptsWhileSending: Set<ID16> = []
    /// How many `request_accepted` rows each DM got this run. A photo's or file's reserve that is
    /// refused `request_pending` compares the count from before it asked: an accept that came
    /// meanwhile makes the refusal older than it, and the upload asks again instead of waiting.
    var acceptCounts: [ID16: Int] = [:]
    /// The connect's request recheck is running (`recheckRequests`): one pass at a time, so a
    /// connection that drops and comes back quickly does not ask twice at once. A connect
    /// meanwhile sets `requestRecheckAgain`, and one more pass follows.
    var requestRecheckRunning = false
    var requestRecheckAgain = false
    /// Where the next recheck's window of waiting DMs starts (newest first): each connect looks
    /// at the next ones, so a request older than the window is reached in turn.
    var requestRecheckOffset = 0
    /// This phone passed the day from which an accept needs proof (`acceptNeedsProof`): never
    /// false again after, for any account on it. `Read`: its file was looked for; `Kept`: it is written.
    var acceptLatched = false
    var acceptLatchRead = false
    var acceptLatchKept = false
    /// `FixedChoices.messagesAcceptProofRequiredFromMs`; tests move it.
    var acceptProofFrom = FixedChoices.messagesAcceptProofRequiredFromMs
    /// One pass of `sendOwedAccepts` at a time.
    var owedAcceptsRunning = false
    /// Accounts whose earlier device lists this run fetched to check an old commit (`chain(of:)`),
    /// and the fetches on their way, which a second caller waits for.
    var listHistoryDone: Set<ID16> = []
    var listHistoryFetches: [ID16: Task<Bool, Never>] = [:]

    // Typing indicators (`MessagesEngine+Typing`). Memory only: nothing about typing is stored.
    /// What this device last told each conversation about its own typing.
    var typingOut: [ID16: TypingOut] = [:]
    /// Who is typing in each conversation, by account.
    var typingIn: [ID16: [ID16: TypingIn]] = [:]
    /// The newest signal's time from each device in each conversation: an older or repeated one
    /// is dropped (typing has no replay record).
    var typingSeen: [TypingSource: UInt64] = [:]
    var typingExpiry: Task<Void, Never>?
    /// Which expiry task is the current one: one that was cancelled never clears its successor.
    var typingExpiryRun = 0
    /// When a sender's device list was last read for a typing signal from a device not known.
    var typingListReads: [ID16: UInt64] = [:]
    /// Senders whose message landed in the batch being processed: their bubbles leave when the
    /// batch is published, with the message.
    var typingEndedInBatch: [(conversation: ID16, account: ID16)] = []

    deinit { try? FileManager.default.removeItem(at: scratchFolder) }

    /// Made by `OwnedMessagesEngine`, one per session. Its Keychain goes through its fence.
    init(_ config: MessagesEngineConfiguration, phone: PhoneShared, host: HostLink, notice: MessagesSessionEnd? = nil) {
        let fence = EngineFence()
        var config = config
        config.secrets = FencedSecrets(inner: config.secrets, fence: fence)
        self.config = config
        self.fence = fence
        self.phone = phone
        self.host = host
        startNotice = notice
        apiBaseURL = config.baseURL ?? config.server.apiBaseURL
        clientHeader = config.clientHeader
        api = MessagesAPI(baseURL: config.baseURL ?? config.server.apiBaseURL, clientHeader: config.clientHeader, transport: config.transport)
    }

    var nowMs: UInt64 { config.now() }

    // MARK: Events

    /// The state as it is now, to the listener `key` (a new one) or to every listener (nil: this
    /// engine just took the place of one that left its session). Heard only while this engine is
    /// the current one (`PhoneShared`). A closed engine sends none.
    nonisolated func greet(_ key: UUID?) {
        spawnOff { await $0.greet(to: key) }
    }

    private func greet(to key: UUID?) async {
        await boot()
        // A left session: nothing of it is shown again.
        guard !hidingAccount else { return }
        let id = ObjectIdentifier(self)
        for event: MessagesBackendEvent in [
            .account(accountState), .connection(connection), .signInMethod(session.flatMap { SignInMethod(rawValue: $0.method) }),
            .profile(currentProfile), .bannedRule(session?.bannedRule), .setupStep(setupStep), .sessionEnd(endNotice),
        ] {
            phone.events.yield(event, from: id, to: key)
        }
        await publishAll()
    }

    func emit(_ event: MessagesBackendEvent) {
        guard !hidingAccount else { return }
        phone.events.yield(event, from: ObjectIdentifier(self))
    }

    var accountState: MessagesAccountState {
        guard booted else { return .loading }
        if signingOut { return .signedOut }
        if updateRequired { return .updateRequired }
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
        emit(.sessionEnd(endNotice))
        emit(.account(accountState))
        emit(.signInMethod(session.flatMap { SignInMethod(rawValue: $0.method) }))
        emit(.bannedRule(session?.bannedRule))
        // The extensions learn of a session that ended or a ban (and its lifting) as Plain does.
        updateSessionFileEnded()
    }

    func setConnection(_ value: MessagesConnection) {
        guard connection != value else { return }
        connection = value
        emit(.connection(value))
        // Without the stream a "stopped" would be missed: no bubble outlives it.
        if value != .connected { clearTypingIn() }
    }

    // MARK: Session file and boot

    private var sessionURL: URL? { config.directory?.appending(path: "session.json") }

    /// Writes `session.json` (signed out: removes it). Never once this engine's session was left
    /// (`fence`): the file is the next session's.
    func saveSession() {
        _ = fence.whileOpen { writeSessionData(session.flatMap { try? JSONEncoder().encode($0) }, signedOut: session == nil) }
    }

    /// `session.json` (or its stand-in without a folder) as `data`; nil with `signedOut` removes
    /// it, nil without it (the session did not encode) leaves it as it is.
    private func writeSessionData(_ data: Data?, signedOut: Bool) {
        guard let data else {
            guard signedOut else { return }
            phone.memory.sessionData = nil
            if let sessionURL { try? FileManager.default.removeItem(at: sessionURL) }
            return
        }
        phone.memory.sessionData = data
        guard let sessionURL, let directory = config.directory else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: sessionURL, options: [.atomic])
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: sessionURL.path
        )
        #endif
    }

    /// The leave's step: `session.json` says signed out, while this engine keeps its session in
    /// memory for the flush behind the screen.
    func writeSignedOutSessionFile() { writeSessionData(nil, signedOut: true) }

    /// Reads the session, the token and the keys. No network, no database unless signed in and
    /// enrolled. Runs once, on the first subscriber (never at launch: the service is made after
    /// the first frame).
    func boot() async {
        // A second caller waits for the boot in progress (its store opening), never returns
        // before it: a background launch's first call may be a notification's reply.
        if bootTask == nil { bootTask = spawn { await $0.bootOnce() } }
        await bootTask?.value
    }

    private func bootOnce() async {
        guard !booted else { return }
        booted = true
        let data = sessionURL.flatMap { try? Data(contentsOf: $0) } ?? phone.memory.sessionData
        session = data.flatMap { try? JSONDecoder().decode(StoredSession.self, from: $0) }
        endNotice = session?.ended ?? (session == nil ? startNotice : nil)
        // Stores of sessions that ended (a Sign Out whose last task never ended, a crash during
        // an erase) go now: nothing of a signed-out account outlives a launch.
        moveLegacyStore()
        sweepStores()
        guard session != nil else { return }
        let raw = (try? config.secrets.read(.session)).flatMap { $0 }
        // A Sign Out keeps its token as pending before it erases anything: a session whose token
        // is pending was being signed out when the app stopped, so the erase finishes now.
        if let raw, let id = PendingSignOuts.id(of: raw), pendingSignOutIDs().contains(id) {
            eraseAtBoot()
            return
        }
        token = raw.map { Base64URL.encode($0) }
        if token == nil { session?.invalid = true }
        // The ask was on screen when Plain last ran: it is there again at once.
        if session?.enrolled != true, session?.keyAsked == true { setupStep = .keyMissing }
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
            Self.logFailure("messages.storeOpen", error)
            self.session?.enrolled = false
        }
    }

    /// Opens the session's store in its own folder (`<root>/Stores/<name>`), naming a new folder
    /// when the session has none yet: every signed-in session writes only there, so what an
    /// ended session's work still writes never reaches the next one's.
    func openStore() throws -> MessagesStore {
        // A left session's engine opens no store: it would name a folder no one removes.
        guard !signingOut else { throw MessagesError.notSignedIn }
        guard config.directory != nil else { return try MessagesStore.inMemory() }
        if session?.store == nil { session?.store = UUID().uuidString }
        guard let folder = storeFolder else { return try MessagesStore.inMemory() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try MessagesStore.open(directory: folder)
    }

    /// The current session's store folder.
    var storeFolder: URL? {
        guard let root = config.directory, let name = session?.store else { return nil }
        return Self.storesFolder(root).appending(path: name, directoryHint: .isDirectory)
    }

    nonisolated static func storesFolder(_ root: URL) -> URL { root.appending(path: "Stores", directoryHint: .isDirectory) }

    /// The App Group's files, while this engine's session was not left (`fence`): from the leave
    /// on, they are the next session's, and this engine reads and writes none of them.
    var sharedFiles: MessagesSharedFiles? { fence.isShut ? nil : config.shared }

    /// The store files a build before per-session folders kept at the root.
    nonisolated static let legacyStoreNames = ["messages.sqlite", "messages.sqlite-wal", "messages.sqlite-shm", "Attachments", "Transfers"]

    func removeStoreFiles() { Self.removeStoreFiles(in: storeFolder) }

    /// A store folder and everything in it.
    nonisolated static func removeStoreFiles(in folder: URL?) {
        guard let folder else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// An upgrade from a build that kept the store at the root: the signed-in session's store,
    /// files and attachments move into a folder of its own, before the store is first opened
    /// (closed, on one volume: renames). A move cut short by a crash is finished at the next
    /// start: each file moves only if it is still at the root.
    private func moveLegacyStore() {
        guard let root = config.directory else { return }
        let fm = FileManager.default
        let legacy = Self.legacyStoreNames.filter { fm.fileExists(atPath: root.appending(path: $0).path) }
        guard !legacy.isEmpty else { return }
        guard session?.enrolled == true else {
            // Signed out, or never enrolled: nothing at the root is anyone's any more.
            for name in legacy { try? fm.removeItem(at: root.appending(path: name)) }
            return
        }
        if session?.store == nil {
            session?.store = UUID().uuidString
            saveSession()
        }
        guard let folder = storeFolder else { return }
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        // The database last, after its WAL: until it moved, the next start finds it at the root
        // and goes on, and a WAL never sits apart from a database it belongs to for good.
        let order = ["Attachments", "Transfers", "messages.sqlite-shm", "messages.sqlite-wal", "messages.sqlite"]
        for name in order where legacy.contains(name) {
            let to = folder.appending(path: name)
            if fm.fileExists(atPath: to.path) { try? fm.removeItem(at: to) }
            do { try fm.moveItem(at: root.appending(path: name), to: to) } catch {
                Self.logFailure("messages.moveLegacyStore", error)
            }
        }
    }

    /// Every store folder but the current session's goes (`bootOnce`), and but those of
    /// sessions this process left whose engine still lets its work go (`PhoneShared`): they go
    /// when that work ended, or at the next launch.
    private func sweepStores() {
        guard let root = config.directory else { return }
        let stores = Self.storesFolder(root)
        let keep = session?.store
        for name in (try? FileManager.default.contentsOfDirectory(atPath: stores.path)) ?? [] where name != keep && !phone.isDetached(folder: name) {
            try? FileManager.default.removeItem(at: stores.appending(path: name))
        }
    }

    /// A Sign Out cut short by the app's end (its token kept as pending, its session still on
    /// the phone): the rest of its erase, at the start, before anything runs.
    private func eraseAtBoot() {
        let account = session.flatMap { ID16(uuidString: $0.accountID) }
        try? config.secrets.deleteDeviceItems()
        if let account { try? config.secrets.delete(.pendingAccountKey(account)) }
        try? config.secrets.delete(.endedSession)
        removeStoreFiles()
        session = nil
        endNotice = nil
        storePhoto(nil)
        saveSession()
        writeSessionFile(signedIn: false)
    }

    // MARK: Lifecycle

    func setActive(_ value: Bool) async {
        await boot()
        active = value
        if value {
            // A sign-out the server never heard of, and a ban that may have been lifted: both
            // asked once per activation, beside everything else (review M15, account minors).
            spawn { await $0.retryPendingSignOut() }
            if session?.banned == true, token != nil { spawn { _ = try? await $0.banRule() } }
            // "Sign in again": was the account deleted since (review N15)?
            if session?.invalid == true { spawn { await $0.checkEndedAccount() } }
            // The Share extension heard the server refuse the session: Plain asks it too.
            spawn { await $0.checkSessionEndMark() }
            // The extensions' copy, written again at each return to Plain: the Share sheet lists
            // from it while Plain is in the background, so it is never older than this run.
            spawn { await $0.writeTrustSnapshotIfNeeded(force: true) }
            await resume()
            // Back from the background with a conversation still on screen: what came meanwhile
            // is read, and its signal runs again.
            if let visible = visibleConversation {
                await markRead(conversationID: visible.uuidString)
                startVisibleSignal()
            }
        } else {
            // Before the stream goes: "stopped" to whoever sees this account typing.
            await stopAllTyping()
            streamTask?.cancel()
            streamTask = nil
            visibleTask?.cancel()
            visibleTask = nil
            setConnection(.offline)
        }
    }

    /// Continues whatever the account's state needs: enrollment, then the loops.
    func resume() async {
        // A left session's engine starts nothing (a late answer that set `active` again).
        guard active, !signingOut, !updateRequired, let session, !session.invalid, !session.banned, let token, session.handle != nil else { return }
        if !session.enrolled || store == nil {
            do { try await runEnrollment(replaceKey: false) } catch {
                Self.logFailure("messages.enroll", error)
                handleSessionError(error, token: token)
                scheduleEnrollRetry(after: error)
                return
            }
        }
        // The account's profile and settings, and history this device holds that the log does not
        // have yet (docs/messages-account-data.md): at every activation, beside the loops, and
        // again at every reconnect (`didConnect`), so what another phone changed while this one
        // was away, and a write that failed, are settled (review N9, sync minors). The settings
        // go first: a new phone knows the account's trust before its queue meets a contact.
        syncAccountData()
        startLoops()
    }

    /// Setup that the network stopped (no answer, a 5xx, a rate limit) tries again by itself
    /// after a rest, for as long as Plain is in front: "Setting up Messages" never sits on a
    /// request that failed once (docs/research/new-device-keys.md §4.3). A conflict (another
    /// device published meanwhile) is tried again too; any other refusal is not.
    private func scheduleEnrollRetry(after error: any Error) {
        guard enrollRetry == nil, let delay = config.enrollRetryDelay, let error = error as? APIError,
              error.isUnknownOutcome || error.status == 429 || error.status == 409
        else { return }
        let epoch = sessionEpoch, sleep = config.sleep
        enrollRetry = spawn(.wake) { engine in
            await sleep(delay)
            guard !Task.isCancelled else { return }
            await engine.retryEnrollment(epoch: epoch)
        }
    }

    private func retryEnrollment(epoch: Int) async {
        // Another session's retry: it ends, and leaves the current one's alone.
        guard sessionEpoch == epoch else { return }
        enrollRetry = nil
        guard active, let session, !session.enrolled || store == nil else { return }
        await resume()
    }

    /// 401 `session_invalid`, 426 and a ban change the account state, whichever call met them
    /// (api §14). `used` is the token the failed call carried, when the caller knows it: an
    /// answer for a session this device no longer holds says nothing about the current one (a
    /// late error for an old sign-in never ends a new one).
    func handleSessionError(_ error: any Error, token used: String? = nil) {
        guard let error = error as? APIError, let code = error.code else { return }
        // Only "this build is too old" holds whatever session the call carried.
        if let used, used != token, code != "upgrade_required" { return }
        switch code {
        case "session_invalid":
            guard session != nil, session?.invalid != true else { return }
            let reason = Self.endReason(error)
            if reason == .accountDeleted {
                // Deleted from another device (or this one's answer was lost): everything this
                // device holds for the account goes, the account key too (review M14).
                // At once, with no suspension: exactly the account this answer was about.
                leaveForDeletedAccount(notice: deletingAccount ? nil : .accountDeleted)
                return
            }
            session?.invalid = true
            session?.ended = reason
            endNotice = reason
            // Another phone ended this session, and the server keeps its token's reason: the
            // token stays as the check credential that tells this phone of a later deletion
            // (review N15). A session that just expired leaves nothing to ask.
            if reason != nil, let token, let raw = Base64URL.decode(token), raw.count == 32 {
                try? config.secrets.write(.endedSession, raw)
            }
            // The token is deleted only if it is still the one that failed (auth §7.3): `used`
            // above, or a call that did not say, in which case the one token this process holds.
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
            spawn { _ = try? await $0.banRule() }
        case "upgrade_required":
            // Kept: later events must not flip the screen back (account minors).
            guard !updateRequired else { return }
            updateRequired = true
            stopLoops()
            emitAccount()
        default: break
        }
    }

    /// The reason a 401 `session_invalid` carries (auth §7.6), when there is one.
    static func endReason(_ error: APIError) -> MessagesSessionEnd? {
        guard case .http(_, _, let body, _) = error else { return nil }
        struct Body: Decodable { let reason: String? }
        return (try? JSONDecoder().decode(Body.self, from: body))?.reason.flatMap(MessagesSessionEnd.init(rawValue:))
    }

    /// Throws when the session this work began under is gone or another took its place.
    func stillCurrent(_ epoch: Int, _ token: String) throws {
        guard sessionEpoch == epoch, self.token == token, session != nil else { throw MessagesError.notSignedIn }
    }

    func setSetupStep(_ step: MessagesSetupStep) {
        guard setupStep != step else { return }
        setupStep = step
        emit(.setupStep(step))
    }

    func stopLoops() {
        stopTransfers()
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

    // MARK: Tasks (starting them: `EngineTasks.swift`)

    /// Plain closed: every task this engine started cancelled and ended (`EngineTasks.close`),
    /// and none starts until `reopen`. Then the loops' state is let go. The store stays open:
    /// whoever closes it next (a test that removes its folder, or changes it) knows nothing
    /// touches it now. A left session's engine is closed by its leaving (`finishLeaving`).
    func close() async {
        active = false
        await tasks.close()
        stopLoops()
        // Ended with the rest: a reopen may start them again.
        keyWatch = nil
        enrollRetry = nil
    }

    /// Lifts `close`: tasks start again (`setActive(true)` starts the loops).
    func reopen() { tasks.open() }

    /// The error a seam method throws, after the session-wide effects. `used`: the token the
    /// failed call carried, when the caller did not go through `authed` (which checks it).
    func surfaced(_ error: any Error, token used: String? = nil) -> MessagesError {
        handleSessionError(error, token: used)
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
            handleSessionError(error, token: token)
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
            await handleSessionError(MessagesAPI.error(status: response.statusCode, data: data, response: response), token: token)
        }
        return (data, response)
    }

    private func boundToken() async -> String? {
        await boot()
        guard let session, session.enrolled, !session.invalid else { return nil }
        return token
    }
}

/// Where a round of `publishAll` is (its test hook).
enum PublishStage: Sendable { case beforeRead, afterRead }

/// Whether the running task is inside a round of `publishAll`.
enum PublishRound {
    @TaskLocal static var inside = false
}
