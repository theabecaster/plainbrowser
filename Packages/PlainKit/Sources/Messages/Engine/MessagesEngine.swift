import BrowserCore
import Foundation
import MessagesCore
import PerfSignposts
import PlainSQLite
import Synchronization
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
    /// Typing's own waits (a signal's gap, a bubble's end): real time, apart from `sleep`, whose
    /// test double jumps the clock. Tests make it a short poll and move the clock themselves.
    var typingWait: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    /// Optional App Group countdowns folder backing `CountdownIntakeJournal` (tests/app wiring;
    /// `nil` leaves no journal attached until `attachCountdownIntakeJournal(_:)` is called).
    var countdownJournalDirectory: URL? = nil
    /// Server-time sampler used by this engine (tests inject an isolated instance so unsampled
    /// clock tests never race with `ServerTime.shared`).
    var serverTime: ServerTime = .shared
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
    /// The list the device that let this one in had accepted (Use Another Device): a head
    /// signed by the key it brought (`joinCheckpointKey`) must be it or chain from it before
    /// this phone enrolls under it, however the key came (protocol §6A step 4). It stays for the
    /// session: a check that fails never drops it, and only a newer scan replaces it.
    var joinCheckpointVersion: UInt64?
    var joinCheckpointHash: String?
    var joinCheckpointKey: String?
    /// The id of the session's token (`PendingSignOuts.id`), written with it at sign-in. The file
    /// and the Keychain item are written apart, and either can fail, so this file names the
    /// account of that token only: an older build's file (no id) or one left from another
    /// session names no token's owner (review rx-adv16).
    var tokenID: String?

    /// The server ended the session that scanned (this device removed, or the key replaced), or
    /// the session is gone without a word: a key a scan brought has nothing left to serve, and
    /// without its checkpoint no later session of the account takes it up again (it goes as an
    /// orphan at the next setup), whatever happened to the note that deletes it.
    mutating func dropJoinCheckpoint() {
        joinCheckpointVersion = nil
        joinCheckpointHash = nil
        joinCheckpointKey = nil
    }

    /// A block list sync that could not finish goes again (`MessagesEngine.blocksSyncOwed`).
    var blocksSyncOwed: Bool?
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
    nonisolated let countdownEffectsStore: CountdownAccountEffectsStore
    /// Durable App Group intake journal attached by the app (`Plain/AppMessages.swift`) or tests.
    var countdownIntakeJournal: CountdownIntakeJournal?
    func attachCountdownIntakeJournal(_ journal: CountdownIntakeJournal?) {
        countdownIntakeJournal = journal
        if let journal {
            for (tag, nextLc) in countdownNextLcByAccount {
                journal.raiseLcFloor(to: nextLc, for: tag)
            }
            if !countdownWorkLive, journal.hasJournalFileOnDisk {
                countdownWorkLive = true
            }
        }
    }

    var session: StoredSession?
    private var tokenStorage: String?
    /// Moves on whenever `token` changes (set, replaced, or cleared); paired with `sessionEpoch`
    /// and `storeEpoch` in `currentBatchEpoch` so invalidating a session makes any running queue
    /// batch stale without disturbing `enroll`'s checks on `sessionEpoch`.
    var tokenEpoch = 0
    var token: String? {
        get { tokenStorage }
        set {
            if tokenStorage != newValue { tokenEpoch += 1 }
            tokenStorage = newValue
        }
    }
    /// The account status asks, numbered, and the newest whose answer applied: an older answer
    /// arriving after it says nothing (two asks at once, an activation's, a push's or the
    /// stream's, can land in either order), while an answer is never lost to a newer ask that
    /// failed.
    var statusAsks = 0
    var statusApplied = 0
    /// Tests: the session file's writes fail (a full disk), so what must survive one is checked.
    var sessionFileWriteFails = false
    func setSessionFileWriteFails(_ value: Bool) { sessionFileWriteFails = value }
    /// Tests: `signouts.json` writes fail while reads still succeed, so Keychain-only pending
    /// sign-outs are exercised even when `.listOrphan` cannot write the list.
    var pendingSignOutsWriteFails = false
    func setPendingSignOutsWriteFails(_ value: Bool) { pendingSignOutsWriteFails = value }
    private var storeStorage: MessagesStore?
    private var ownStorage: OwnIdentity?
    /// Moves on with every assignment to `store` (nil included); paired with `sessionEpoch` and
    /// `tokenEpoch` in `currentBatchEpoch` so any sign-in, erase, token change, or store
    /// replacement makes an older queue batch see nil `store` and `own` without disturbing
    /// `enroll`'s checks on `sessionEpoch`.
    var storeEpoch = 0
    /// The `currentBatchEpoch` of the queue batch running on the current task, if any.
    @TaskLocal static var batchEpoch: Int? = nil

    var currentBatchEpoch: Int { sessionEpoch + storeEpoch + tokenEpoch }

    /// True when the current task runs a queue batch whose session, store, or token has since changed.
    var batchIsStale: Bool {
        if let batch = Self.batchEpoch, batch != currentBatchEpoch { return true }
        return false
    }

    var store: MessagesStore? {
        get { batchIsStale ? nil : storeStorage }
        set {
            storeStorage = newValue
            storeEpoch += 1
        }
    }
    var deviceKey: DeviceKey?
    var own: OwnIdentity? {
        get { batchIsStale ? nil : ownStorage }
        set { ownStorage = newValue }
    }

    /// Closes and clears the underlying store directly (teardown can start from inside a batch
    /// whose epoch has already advanced).
    func closeStore() {
        storeStorage?.close()
        store = nil
    }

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
    /// Observer registered on `config.serverTime` only while a queued countdown action waits on an
    /// unsampled clock (§14 G2), waking the outbox off the main thread when the first sample arrives.
    var serverTimeObserverID: UUID?
    /// Set when a write failure prevented resetting an `.inFlight` countdown action to `.queued`;
    /// cleared ONLY after a successful `resetInFlightToQueued` write, retried with bounded backoff
    /// and again at the next activation or store-ready event (F16).
    var needsCountdownInFlightReset = false
    /// Number of consecutive failed `.inFlight -> .queued` reset retries since the last trigger.
    var countdownInFlightResetAttempts = 0
    /// Bounded-backoff retry task for `needsCountdownInFlightReset`.
    var countdownInFlightResetTask: Task<Void, Never>?
    #if DEBUG
    /// Invoked after each `attemptCountdownInFlightReset` write attempt (`true` = succeeded,
    /// `false` = failed) for deterministic write-failure recovery tests (F16).
    var onCountdownInFlightResetAttempt: (@Sendable (Bool) -> Void)?
    #endif
    /// A run of `flushReports` is under way: a reconnect does not start a second.
    var flushingReports = false
    /// Reports being posted now, by id: the sheet's send and a flush never post the same one.
    var reportsInFlight: Set<ID16> = []
    var visibleTask: Task<Void, Never>?
    var visibleConversation: ID16?
    var connection: MessagesConnection = .offline
    var pushToken: (token: Data, sandbox: Bool)?
    /// The Live Activities push-to-start token as the app last read it (countdowns tier B): nil
    /// until read, `.clear` while Live Activities are off.
    var activityToken: Wire.PushRegistration.ActivityToken?
    /// Queue reads in progress: countdown reminders wait for them (§14.8 R2).
    var queueDrains = 0
    /// The queue was read to its end at least once since launch: before that, a pushed card's
    /// message may still be on its way (§14 L9).
    var queueCaughtUpOnce = false
    /// Queue reads that reached the end, counted.
    var queueDrainsCompleted = 0
    /// True once the signed-in account has any live countdown work (a countdown fold or event row
    /// in SQLite, a non-terminal `countdown_action`, local countdown/card state, an unrepaired
    /// leave cut, a durable effects entry, a journal bucket, a live Live Activity card, or a
    /// pending/delivered countdown reminder). While `false`, only the countdown effects runner
    /// (ordinary non-stop triggers `.drained`, `.schedulePass`, `.chatOpen`, `.plainReaction` and
    /// passive runner lifecycle triggers) and intake-journal access (`drainQueue` skipping
    /// `allocateCountdownLc` / `recordQueueReadCompletion`, `messages` skipping `journal.entries`,
    /// and leave/block journal cuts) stay idle; SQLite store reads and writes that keep data
    /// correct always run. Reset on account change and recomputed from one cheap indexed read at
    /// store open and session adoption.
    var countdownWorkLive = false
    /// Process-wide countdown effects runner (weakly held on the engine actor — no main-thread lock
    /// and no retain cycle through `EngineCountdownFacts`).
    weak var countdownEffectsRunner: CountdownEffectsRunner?
    var countdownEffects: CountdownEffectsRunner? { countdownEffectsRunner }
    /// Ordered countdown triggers buffered while no runner is attached or while attach replay /
    /// serial delivery is in flight (L2 r1 #15).
    var pendingCountdownEffects: [PendingCountdownEffect] = []
    #if DEBUG
    /// Hard total cap on `pendingCountdownEffects` before lossless overflow compaction triggers;
    /// injectable for tests (defaults to `CountdownChoices.maxBufferedEffectsBeforeAttach`).
    var countdownEffectsBufferLimit: Int = CountdownChoices.maxBufferedEffectsBeforeAttach
    #endif
    /// Set when `pendingCountdownEffects` overflows `countdownEffectsBufferLimit`; survives detach
    /// and runner replacement, and clears only after `handleFullReconcile()` completes on an
    /// attached runner with no newer overflow (L2 r2 part G follow-up 2).
    var needsFullReconcile = false
    /// Monotonic epoch bumped whenever `needsFullReconcile` is set or a full-reconcile-derivable
    /// event is dropped in overflow mode, preventing an in-flight reconcile from clearing a newer
    /// overflow.
    var countdownReconcileEpoch: UInt64 = 0
    /// Single serial task delivering buffered/replayed countdown triggers in order on the attached
    /// runner so live events never overtake replay or each other.
    var countdownDeliveryTask: Task<Void, Never>?
    /// Monotonic generation bumped when the attached runner changes so a superseded delivery task
    /// stops cleanly without disturbing a newer attach.
    var countdownAttachGeneration: UInt64 = 0
    /// In-flight sign-out fast-path task kicked off by `performEraseLocal` / session end (or
    /// replayed on attach) so `signOut()`, `deleteAccount()`, and `confirmAccountSwitch()` can
    /// await `handleSignOut`. Cleared only when the task finishes (if still current), never while
    /// a sign-out (live or replayed) is still pending in `pendingCountdownEffects` or in flight.
    var lastCountdownSignOutTask: Task<Void, Never>?
    /// Number of `.signOut` deliveries currently in flight on any runner (including a superseded
    /// runner that already popped `.signOut` before replacement or detach).
    var countdownSignOutsInFlight = 0
    /// Monotonic generation identifying the current `lastCountdownSignOutTask` so an earlier task
    /// finishing never clears a newer task's handle.
    var countdownSignOutTaskGeneration: UInt64 = 0
    /// Continuation backing the currently active `lastCountdownSignOutTask`; finished only once
    /// every pending and in-flight sign-out has been applied by a runner (or in `deinit`).
    var countdownSignOutContinuation: AsyncStream<Void>.Continuation?
    /// Lock-free counter of non-nil `attachCountdownEffects` hops currently in progress from
    /// `MessagesService` before entering `attachCountdownEffects(_:fromServiceHop:)` (I1 #2).
    nonisolated let countdownAttachesInProgress = CountdownAttachCounter()
    /// Callers of `signOut()`, `deleteAccount()`, and `confirmAccountSwitch()` waiting for a
    /// queued countdown sign-out ONLY while a runner is attached or an attach is in progress (I1 #2).
    var countdownSignOutCallers: [CheckedContinuation<Void, Never>] = []
    /// Per-account next local order number (`lc`) used when no `CountdownIntakeJournal` is
    /// attached; seeded monotonically above SQLite's durable `countdown_account_meta`,
    /// `countdown_action`, `countdown_cut`, `countdown_local`, and `countdown_card_local` values.
    var countdownNextLcByAccount: [String: Int64] = [:]
    var pushRegistering = false
    var pushRegisterAgain = false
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
    var processGate: Task<Void, Never>?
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
    var loadTasks: [Int64: (id: UUID, task: Task<Void, Never>)] = [:]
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
    var scanContinuations: [UUID: AsyncStream<CodeScan>.Continuation] = [:]
    /// Told the account id of each person who accepts this account's request, live.
    var acceptContinuations: [UUID: AsyncStream<String>.Continuation] = [:]

    // The profile's photo, read once from its file (`MessagesEngine+Profile`).
    var profilePhoto: Data?
    var profilePhotoLoaded = false
    var profileSyncing = false
    /// `syncAccountData` passes under way (tests wait for them to end: `closeForTest`).
    var accountDataSyncs = 0
    /// `didConnect` passes under way (as `accountDataSyncs`).
    var connectWorks = 0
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
    var publishWaiters: [(target: UInt64, done: CheckedContinuation<Void, Never>)] = []
    /// Tests only: called in each round of `publishAll` before its read (false: the read fails)
    /// and between its read and its lists going out.
    var publishHook: (@Sendable (PublishStage) async -> Bool)?
    func setPublishHook(_ hook: (@Sendable (PublishStage) async -> Bool)?) { publishHook = hook }
    /// Tests only: called in a sweep between its read of what names the files and its removals.
    var sweepHook: (@Sendable () async -> Void)?
    func setSweepHook(_ hook: (@Sendable () async -> Void)?) { sweepHook = hook }
    /// Tests only: called right after an applied message, history delete/unsend, local Delete
    /// for Me, or remote block transaction commits and publishes `.messagesCommitted`, before
    /// post-commit async work (Codex round 47, item 1; Codex round 48, item 1; Codex round 49,
    /// item 4; Codex round 50, item 1).
    var applyAfterCommit: (@Sendable () async -> Void)?
    func setApplyAfterCommit(_ hook: (@Sendable () async -> Void)?) { applyAfterCommit = hook }
    /// Tests only: called in `processNow` right before each row is handled.
    var queueRowBeforeHandle: (@Sendable () async -> Void)?
    func setQueueRowBeforeHandle(_ hook: (@Sendable () async -> Void)?) { queueRowBeforeHandle = hook }
    /// Tests only: called in `applyBody` right after its committing write returns.
    var applyAfterWrite: (@Sendable () async -> Void)?
    func setApplyAfterWrite(_ hook: (@Sendable () async -> Void)?) { applyAfterWrite = hook }
    #if DEBUG
    /// Tests only: called in `removeStoreFiles` right before removing store files on disk (L2 r1 #5).
    var beforeRemoveStoreFiles: (@Sendable () -> Void)?
    func setBeforeRemoveStoreFiles(_ hook: (@Sendable () -> Void)?) { beforeRemoveStoreFiles = hook }
    #endif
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
    /// Settings passes started, and the calls waiting for a pass that began after them
    /// (`syncSettings`), each told whether that pass read the record.
    var settingsPasses: UInt64 = 0
    var settingsWaiters: [(pass: UInt64, done: CheckedContinuation<Bool, Never>)] = []
    var historyFlushing = false
    var historyFlushAgain = false
    /// Flush passes started, and the calls waiting for a pass to end (`flushHistory`).
    var historyFlushPasses: UInt64 = 0
    var historyFlushWaiters: [(pass: UInt64, done: CheckedContinuation<Void, Never>)] = []
    var historyReading = false
    var historyReadAgain = false
    /// Read passes started, and the calls waiting for a pass to end (`readHistory`).
    var historyReadPasses: UInt64 = 0
    var historyReadWaiters: [(pass: UInt64, done: CheckedContinuation<Bool, Never>)] = []
    /// An upload waits out `historyUploadDelay`; batches meanwhile join it.
    var historyFlushScheduled = false
    /// Senders whose device lists one history pass already fetched again (review N7).
    var historyRefreshed: Set<ID16> = []

    // Sign-in and enrollment in progress.
    /// Moves on with every sign-in and every erase: work begun under an older value stops
    /// before it writes (a Sign Out during setup stays signed out).
    var sessionEpoch = 0
    /// Bumped whenever the vault is emptied (Delete Account, another account signed in): an answer
    /// that left before never writes into it after (`checkEndedAccount`).
    var vaultGeneration = 0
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
    /// Use Another Device's state (MessagesEngine+Join.swift).
    var joins = JoinEngineState()
    /// Why the session ended (`MessagesSessionEnd`), until read or signed in again. Kept here
    /// too because an account deleted elsewhere leaves no session to keep it in.
    var endNotice: MessagesSessionEnd?
    /// The server refused this build (426): it stays so until Plain is updated (a new process).
    var updateRequired = false
    /// Delete Account is running on this phone.
    var deletingAccount = false
    /// The ids of sign-outs the server has not confirmed (their tokens are Keychain items), when
    /// there is no folder to keep them in (tests).
    var memorySignOuts: [String] = []
    /// Token ids the server last said are live (200 on `/v1/account/status`), or live signed-out
    /// tokens whose pending sign-out could not be persisted yet (`AccountLifecycle.State`).
    var liveTokens: Set<ID16> = []
    /// Accounts whose Delete Account (`deleteEverything`) did not finish yet, with their scope,
    /// when there is no folder to keep them in (tests).
    var memoryPendingDeletes: [ID16: AccountLifecycle.DeletionScope] = [:]
    /// Pending sign-out token ids currently being signed out on the server, so concurrent passes
    /// never sign out the same token twice.
    var signingOutIDs: Set<ID16> = []
    /// FIFO gate serializing local lifecycle transitions on this engine (`AccountLifecycle`).
    let lifecycleGateID = UUID()
    var lifecycleGateHeld = false
    var lifecycleGateWaiters: [CheckedContinuation<Void, Never>] = []
    /// `forget-joined-key` where there is no folder to keep it in (tests).
    var joinedToForgetInMemory: Set<String> = []
    /// A sign-out's leftovers (`SignOutLeftovers`) by id, when there is no folder (tests).
    var memoryLeftovers: [String: Data] = [:]
    /// Counts block changes (Block, Unblock, a `block` row): a block list read meanwhile is read
    /// again (`syncBlocks`).
    var blockChanges = 0
    /// Block or Unblock calls under way: a list read during one may be older than its change.
    var blocksInFlight = 0
    /// A block list sync is running (`syncBlocks`): one at a time, because an older list applied
    /// after a newer sync saved the restore mark would delete a block that went back up. A sync
    /// asked for meanwhile (`blocksSyncAgain`) runs when it ends.
    var blocksSync: Task<Bool, Never>?
    var blocksSyncAgain = false
    /// Test seam: runs in `syncBlocks` after its sync ended, before the caller gets the answer.
    var blocksSyncAfterWait: (@Sendable () async -> Void)?
    func setBlocksSyncAfterWait(_ work: (@Sendable () async -> Void)?) { blocksSyncAfterWait = work }
    /// A block list sync that could not finish (the network, a failed read or write): it goes
    /// again at the next connect, and after a rest when this phone's storage failed
    /// (`blocksRetry`, one at a time), until one finishes. Kept in the session file, not the
    /// store, so a relaunch keeps it even when the store's reads were failing.
    var blocksSyncOwed: Bool {
        get { session?.blocksSyncOwed == true }
        set {
            // Written again while the file does not hold it yet: storage that failed the store
            // may fail the session file too.
            guard session != nil, blocksSyncOwed != newValue || !blocksOwedSaved else { return }
            session?.blocksSyncOwed = newValue ? true : nil
            blocksOwedSaved = saveSession()
            // Whatever the network does next, the write goes again until it holds.
            if newValue, !blocksOwedSaved { scheduleBlocksRetry() }
        }
    }
    /// The session file holds `blocksSyncOwed` as it is now: the last write of it held.
    var blocksOwedSaved = true
    var blocksRetry: Task<Void, Never>?
    /// The pass over pending sign-outs in progress: passes run one after another, and an
    /// enrollment waits for it (a reinstall's old entry must read as signed out first).
    var signOutTask: Task<Void, Never>?
    /// The server side of the last Sign Out, which runs after the erase.
    var leavingTask: Task<Void, Never>?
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

    // Comment mentions (`MessagesEngine+CommentMentions`).
    /// Tests script the comments server here; nil makes the real calls.
    var commentsRemote: (any CommentMentionsRemote)?
    func setCommentsRemote(_ remote: (any CommentMentionsRemote)?) { commentsRemote = remote }
    /// The reads' client (no account), made on the first read.
    var commentsReader: CommentsClient?
    /// Posts of a comment under way now, by comment id: a reconcile never asks about one.
    var commentPostsInFlight: [String: Int] = [:]
    /// Deletes within the window under way now, by comment id: a settle never repeats one.
    var commentDeletesInFlight: Set<String> = []
    /// The one Delete of each comment under way (a sheet's or the upkeep's), by comment id:
    /// another tap of Delete on the same comment (a second sheet) joins it, and the upkeep
    /// leaves it alone, so two requests never settle one row against each other.
    var commentDeleteTasks: [String: (run: Int, task: Task<CommentDeleteOutcome, Never>)] = [:]
    var commentDeleteRun = 0
    /// The Clears of comment mentions (`CommentClearFence`): read by the actor before a request
    /// leaves, and inside a write's own transaction, so neither can come after a Clear began.
    let commentClearFence = CommentClearFence()
    /// Moves on as each Clear History and Data begins, before it removes anything.
    var commentClearGeneration: Int { commentClearFence.generation }
    /// Clears begun and not yet ended: no DELETE leaves while one runs.
    var commentClearsRunning: Int { commentClearFence.running }
    /// Tests run something after a Remove My Name was answered, before its mark is written.
    var commentRemovalBeforeWrite: (@Sendable () async -> Void)?
    func setCommentRemovalBeforeWrite(_ work: (@Sendable () async -> Void)?) { commentRemovalBeforeWrite = work }
    /// Deletes that wait for the running Clears to end before they claim their row.
    var commentClearWaiters: [CheckedContinuation<Void, Never>] = []
    /// Tests run something after a Delete's claim committed, before its request may leave.
    var commentDeleteAfterClaim: (@Sendable () async -> Void)?
    func setCommentDeleteAfterClaim(_ work: (@Sendable () async -> Void)?) { commentDeleteAfterClaim = work }
    /// Tests run something after pending retractions are read, before each row's request.
    var commentRetractionBeforeRequest: (@Sendable () async -> Void)?
    func setCommentRetractionBeforeRequest(_ work: (@Sendable () async -> Void)?) { commentRetractionBeforeRequest = work }
    /// Tests hold the boot here, before an enrolled store opens.
    var bootHold: (@Sendable () async -> Void)?
    func setBootHold(_ hold: (@Sendable () async -> Void)?) { bootHold = hold }
    /// Tests: how many Delete taps joined one already under way.
    var commentDeleteJoins = 0
    /// Which publication of the pending Deletes is the latest: an older read that comes back
    /// later, or one begun before a Sign Out, is never emitted.
    var commentsDeletingGeneration = 0
    /// The pending Deletes last published, with the store they were read from.
    var commentsDeletingKnown: (store: MessagesStore, ids: Set<UUID>)?
    /// The last read of the pending Deletes failed: the upkeep reads and publishes them again.
    var commentsDeletingStale = false
    /// Tests: the next reads of the pending Deletes fail while this answers true.
    var commentsDeletingReadFails: (@Sendable () async -> Bool)?
    func setCommentsDeletingReadFails(_ fails: (@Sendable () async -> Bool)?) { commentsDeletingReadFails = fails }
    /// Tests: publications begun and not yet ended (emitted or dropped).
    var commentsDeletingUnderWay = 0
    /// Tests run something between a publication's read and its emit.
    var commentsDeletingAfterRead: (@Sendable () async -> Void)?
    func setCommentsDeletingAfterRead(_ work: (@Sendable () async -> Void)?) { commentsDeletingAfterRead = work }
    /// Tests: the upkeep's check of what is owed, in place of the store's (a read that fails).
    var commentOwedCheck: (@Sendable (MessagesStore) async throws -> Bool)?
    func setCommentOwedCheck(_ check: (@Sendable (MessagesStore) async throws -> Bool)?) { commentOwedCheck = check }
    /// How often the upkeep runs again while something waits and Plain is online; nil never
    /// (tests run it by hand).
    var commentUpkeepEvery: TimeInterval? = FixedChoices.commentMentionUnknownAfter
    func setCommentUpkeepEvery(_ value: TimeInterval?) { commentUpkeepEvery = value }
    var commentUpkeepTask: Task<Void, Never>?
    /// Which armed upkeep is the current one: one that was cancelled never clears its successor.
    var commentUpkeepRun = 0
    /// A step asked for the upkeep while one was armed: an armed check that read before that
    /// step's write looks again once it is done.
    var commentUpkeepRecheck = false
    /// A late card's take-back that the store could not record as owed (its reopen and its
    /// unsends both failed): the upkeep stays armed for it.
    var commentLateTakeBackOwed = false
    /// Take-back passes running, by comment key, with whether another was asked meanwhile (it
    /// runs after, never beside: Codex code rounds 40 and 41).
    var commentTakeBacksRunning: [String: Bool] = [:]
    /// A late-card scan is running, and whether another was asked meanwhile.
    var commentLateScanRunning = false
    var commentLateScanAgain = false
    /// Tests: runs inside each take-back pass once it has read the cards, before any unsend.
    var commentTakeBackAfterRead: (@Sendable () async -> Void)?
    func setCommentTakeBackAfterRead(_ work: (@Sendable () async -> Void)?) { commentTakeBackAfterRead = work }
    var commentUpkeepRunning = false
    /// Tests run something between a post's answer and its cards' enqueue (a Clear, a Delete).
    var commentMentionBeforeEnqueue: (@Sendable () async -> Void)?
    func setCommentMentionBeforeEnqueue(_ work: (@Sendable () async -> Void)?) { commentMentionBeforeEnqueue = work }
    /// Tests run something between a post's reservations and its request (a switch of account).
    var commentMentionAfterFreeze: (@Sendable () async -> Void)?
    func setCommentMentionAfterFreeze(_ work: (@Sendable () async -> Void)?) { commentMentionAfterFreeze = work }

    private var continuations: [UUID: AsyncStream<MessagesBackendEvent>.Continuation] = [:]

    deinit {
        if let observerID = serverTimeObserverID {
            config.serverTime.removeSampleObserver(observerID)
        }
        // A listener never holds the engine; the engine ends its listeners.
        for c in continuations.values { c.finish() }
        for c in scanContinuations.values { c.finish() }
        for c in acceptContinuations.values { c.finish() }
        for waiter in countdownSignOutCallers { waiter.resume() }
        countdownSignOutContinuation?.finish()
        try? FileManager.default.removeItem(at: scratchFolder)
    }

    init(_ config: MessagesEngineConfiguration) {
        self.config = config
        apiBaseURL = config.baseURL ?? config.server.apiBaseURL
        clientHeader = config.clientHeader
        api = MessagesAPI(
            baseURL: config.baseURL ?? config.server.apiBaseURL,
            clientHeader: config.clientHeader,
            transport: config.transport,
            serverTime: config.serverTime
        )
        countdownEffectsStore = CountdownAccountEffectsStore(storeDirectory: config.directory)
        countdownIntakeJournal = config.countdownJournalDirectory.map { CountdownIntakeJournal(directory: $0) }
    }

    var nowMs: UInt64 { config.now() }

    // MARK: Events

    nonisolated func events() -> AsyncStream<MessagesBackendEvent> {
        AsyncStream { continuation in
            let key = UUID()
            continuation.onTermination = { [weak self] _ in Task { await self?.removeContinuation(key) } }
            Task { await self.addContinuation(key, continuation) }
        }
    }

    private func addContinuation(_ key: UUID, _ continuation: AsyncStream<MessagesBackendEvent>.Continuation) async {
        continuations[key] = continuation
        await boot()
        // Pending Deletes before the account: no comment screen reads a thread without them.
        if let deleting = await commentsDeletingForSubscriber() { continuation.yield(.commentsDeleting(deleting)) }
        continuation.yield(.account(accountState))
        continuation.yield(.sessionAccountID(session?.accountID))
        continuation.yield(.connection(connection))
        continuation.yield(.signInMethod(session.flatMap { SignInMethod(rawValue: $0.method) }))
        continuation.yield(.profile(currentProfile))
        continuation.yield(.bannedRule(session?.bannedRule))
        continuation.yield(.setupStep(setupStep))
        continuation.yield(.sessionEnd(endNotice))
        await publishAll()
    }

    private func removeContinuation(_ key: UUID) { continuations[key] = nil }

    func emit(_ event: MessagesBackendEvent) {
        for c in continuations.values { c.yield(event) }
        if case .account(let state) = event { noteSettingUpForExtensions(state) }
    }

    var accountState: MessagesAccountState {
        guard booted else { return .loading }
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
        emit(.sessionAccountID(session?.accountID))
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
    /// Tests without a folder keep the session here.
    private var memorySession: Data?

    /// Writes the session to disk. False when it could not: a caller that must not go on before
    /// the session is on disk (a session's end, before its token goes) checks it.
    @discardableResult
    func saveSession() -> Bool {
        guard let session else {
            memorySession = nil
            guard let sessionURL, FileManager.default.fileExists(atPath: sessionURL.path) else { return true }
            return (try? FileManager.default.removeItem(at: sessionURL)) != nil
        }
        guard let data = try? JSONEncoder().encode(session) else { return false }
        memorySession = data
        guard let sessionURL, let directory = config.directory else { return true }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do { try data.write(to: sessionURL, options: [.atomic]) } catch {
            blocksOwedSaved = false
            return false
        }
        blocksOwedSaved = true
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: sessionURL.path
        )
        #endif
        return true
    }

    /// Reads the session, the token and the keys. No network, no database unless signed in and
    /// enrolled. Runs once, on the first subscriber (never at launch: the service is made after
    /// the first frame).
    func boot() async {
        // A second caller waits for the boot in progress (its store opening), never returns
        // before it: a background launch's first call may be a notification's reply.
        if bootTask == nil { bootTask = MessagesEngine.$batchEpoch.withValue(nil) { Task { await self.bootOnce() } } }
        await bootTask?.value
    }

    private func bootOnce() async {
        guard !booted else { return }
        booted = true
        let data = sessionURL.flatMap { try? Data(contentsOf: $0) } ?? memorySession
        session = data.flatMap { try? JSONDecoder().decode(StoredSession.self, from: $0) }
        endNotice = session?.ended
        // Read apart from a failure: only a token that is surely gone says the session is over.
        let read = Result { try config.secrets.read(.session) }
        let raw = (try? read.get()).flatMap { $0 }
        let signingOut = raw.flatMap(PendingSignOuts.id(of:)).map { id in
            pendingSignOutIDs().contains(id) || ((try? config.secrets.signOutTokenIDs()) ?? []).contains(id)
        } ?? false
        // A joined key noted to go (a sign-out the app stopped in, or one that met a locked
        // phone) goes now.
        forgetNotedJoinedKeys()
        // The launch's sweep (reset-extra-inventory.md): whatever an older build left where the
        // steps below and later may destroy it is in the vault first. A failure is tried again
        // by each of those steps, which destroy nothing without it.
        do { try sweepTokens() } catch { Self.logFailure("messages.resetProof", error) }
        guard session != nil else {
            _ = await sweepOrphanCountdownJournalBuckets(
                expectedIdentity: .signedOut,
                expectedSessionEpoch: currentBatchEpoch
            )
            return
        }
        // A Sign Out keeps its token as pending before it erases anything: a session whose token
        // is pending was being signed out when the app stopped, so the erase finishes now.
        if signingOut {
            // An erase the vault cannot back yet erases nothing (review rx-code16): the session
            // counts as ended, so its token is never used again, and the next start, sign-in or
            // Sign Out sweeps it and finishes.
            if !runLifecycleSync(.signOut) {
                session?.invalid = true
                saveSession()
            }
            _ = await sweepOrphanCountdownJournalBuckets(
                expectedIdentity: .signedOut,
                expectedSessionEpoch: currentBatchEpoch
            )
            return
        }
        // An ended session's token is never used again (a reset proof may still sit there).
        token = session?.invalid == true ? nil : raw.map { Base64URL.encode($0) }
        if token == nil {
            // A session whose token is gone though nothing marked its end (an erase that could
            // not delete the session's file): its scan's checkpoint goes with it, so a key a scan
            // brought never serves a later sign-in on its word (review adv24).
            if case .success(nil) = read, session?.invalid != true {
                session?.dropJoinCheckpoint()
                session?.invalid = true
                saveSession()
            }
            session?.invalid = true
        }
        // The ask was on screen when Plain last ran: it is there again at once.
        if session?.enrolled != true, session?.keyAsked == true { setupStep = .keyMissing }
        if session?.enrolled == true {
            if let bootHold { await bootHold() }
            await openEnrolledStore()
            await dropIdleCommentMentions()
        }
        let bootIdentity = currentCountdownAccountIdentity(ensureSecret: false)
        let bootEpoch = currentBatchEpoch
        _ = await sweepOrphanCountdownJournalBuckets(
            expectedIdentity: bootIdentity,
            expectedSessionEpoch: bootEpoch
        )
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
            // Ensure `.countdownTagKey` exists for already-enrolled installs regardless of Live
            // Activities settings so notification decoration always has a tag once unlocked (F5).
            let tag = CountdownAccountTag.make(account: account, ensuringIn: config.secrets)
            await refreshCountdownWorkLive(in: store, account: account, accountTag: tag)
            if countdownWorkLive, let tag, !tag.isEmpty {
                _ = try? await CountdownActionStore.adoptLegacyActions(to: tag, in: store)
                needsCountdownInFlightReset = true
                _ = await attemptCountdownInFlightReset(
                    resetBackoff: true,
                    scheduleRetryOnFailure: true,
                    wakeOutboxOnSuccess: false
                )
                if let sampledNow = sampledServerNowMs {
                    _ = await runCountdownRetentionMaintenance(for: tag, sampledNowMs: sampledNow)
                }
            }
            writeSessionFile(signedIn: true)
        } catch {
            Self.logFailure("messages.storeOpen", error)
            self.session?.enrolled = false
        }
    }

    func openStore() throws -> MessagesStore {
        if let directory = config.directory { return try MessagesStore.open(directory: directory) }
        return try MessagesStore.inMemory()
    }

    /// The store's database is on disk (open or not).
    func storeFilesExist() -> Bool {
        guard let directory = config.directory else { return false }
        return FileManager.default.fileExists(atPath: directory.appending(path: "messages.sqlite").path(percentEncoded: false))
    }

    func removeStoreFiles() {
        #if DEBUG
        beforeRemoveStoreFiles?()
        #endif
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
            // A sign-out the server never heard of, then the start's owed clean-up and ended-token
            // status checks (review M15, N15, auth §7.8), run in order so the pending retry and
            // status checks never race on the same token.
            MessagesEngine.$batchEpoch.withValue(nil) {
                _ = Task {
                    await self.retryPendingSignOut()
                    await self.checkEndedAccount()
                }
            }
            if session?.banned == true, token != nil {
                Task { _ = try? await self.banRule() }
                // Messages does not connect while banned, so the connect's comment upkeep never
                // runs: each activation (a relaunch's first included) runs it here, and it arms
                // its own next run while a Delete is still pending.
                Task { await self.commentMentionsUpkeep() }
            }
            // The Share extension heard the server refuse the session: Plain asks it too.
            Task { await self.checkSessionEndMark() }
            // The extensions' copy, written again at each return to Plain: the Share sheet lists
            // from it while Plain is in the background, so it is never older than this run.
            Task { await self.writeTrustSnapshotIfNeeded(force: true) }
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
            disarmServerTimeObserverForOutbox()
            cancelCountdownInFlightResetRetry(clearObligation: false)
            setConnection(.offline)
        }
    }

    /// Continues whatever the account's state needs: enrollment, then the loops.
    func resume() async {
        guard active, !updateRequired, let session, !session.invalid, !session.banned, let token, session.handle != nil else { return }
        if !session.enrolled || store == nil {
            do { try await runEnrollment(replaceKey: false) } catch {
                Self.logFailure("messages.enroll", error)
                handleSessionError(error, token: token)
                scheduleEnrollRetry(after: error)
                // The card's line says why setup is not moving (key-recovery-design §2), and
                // whether a scan can bring the key.
                if let error = error as? APIError, error.isUnknownOutcome {
                    setSetupProblem(error.status == nil ? .offline : .unreachable)
                } else {
                    setSetupProblem(nil)
                }
                if setupStep == .keyMissing || setupStep == .tooManyDevices { await refreshJoinAvailability() }
                return
            }
        }
        setSetupProblem(nil)
        emit(.joinedKey(holdsJoinedKey()))
        // A device that can scan says so; the codes other devices show now; a late copy of a key
        // this device replaced is written over (key-recovery-design §4.1, §7.3).
        Task {
            await self.reportJoinCapable()
            await self.refreshLiveJoins()
            await self.repairSyncedAccountKey()
        }
        // The account's profile and settings, and history this device holds that the log does not
        // have yet (docs/messages-account-data.md): at every activation, beside the loops, and
        // again at every reconnect (`didConnect`), so what another phone changed while this one
        // was away, and a write that failed, are settled (review N9, sync minors). The settings
        // go first: a new phone knows the account's trust before its queue meets a contact.
        syncAccountData()
        if needsCountdownInFlightReset {
            _ = await attemptCountdownInFlightReset(
                resetBackoff: true,
                scheduleRetryOnFailure: true,
                wakeOutboxOnSuccess: false
            )
        }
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
        enrollRetry = MessagesEngine.$batchEpoch.withValue(nil) {
            Task { [weak self] in
                await sleep(delay)
                guard !Task.isCancelled else { return }
                await self?.retryEnrollment(epoch: epoch)
            }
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
    /// `asksRule` false: the refusal answered the status call itself, which is not asked again
    /// from here (review 127-1: a server refusing every status call would be asked without end).
    func handleSessionError(_ error: any Error, token used: String? = nil, asksRule: Bool = true) {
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
                MessagesEngine.$batchEpoch.withValue(nil) {
                    _ = runLifecycleSync(.deleteAccount, notice: deletingAccount ? nil : .accountDeleted)
                }
                return
            }
            // This device's own copy of the key (key-recovery-design §7.3): a replacement elsewhere
            // made it worthless, and a removal ends a key a scan brought, so a borrowed or lost
            // phone the owner removed keeps nothing. Both go on the server's word: a key a scan
            // brought is still on the device that let this one in, and a replaced key is one the
            // server could retire by itself (Start Fresh needs only a session). A key nothing has
            // settled (made here, iCloud Keychain without it) may be the account's only copy: it
            // stays, as at every end of a session (`eraseLocalNow`).
            // A joined key goes the durable way, noted before the token goes (`forgetJoinedKey`):
            // a locked phone cannot read or delete it now, and the note finishes it at the next
            // start or sign-in (review final25/adv17).
            if let account = session.flatMap({ ID16(uuidString: $0.accountID) }), reason == .replaced || reason == .removed {
                do { try forgetJoinedKey(of: account) } catch {
                    if (try? config.secrets.localAccountKey(account))?.provenance == .joined {
                        try? config.secrets.deleteLocalAccountKey(account)
                    }
                }
                if reason == .replaced { try? config.secrets.dropSettledLocalCopy(account) }
            }
            // A key a scan brought serves no later session of the account once the server
            // removed this device or replaced the key: its checkpoint goes now, whether or not
            // its note or its delete above worked (a locked phone, a full disk: review adv24).
            if reason == .replaced || reason == .removed { session?.dropJoinCheckpoint() }
            let computedTag = session.flatMap { ID16(uuidString: $0.accountID) }
                .flatMap { CountdownAccountTag.make(account: $0, readingFrom: config.secrets) }
            let signOutTag = (computedTag?.isEmpty == false) ? computedTag! : CountdownAccountEffectsStore.anyAccountSignOutTag
            try? countdownIntakeJournal?.markAllTapsLostSync(for: signOutTag, retiringEpoch: currentBatchEpoch)
            try? countdownEffectsStore.openSignOutSync(for: signOutTag)
            countdownWorkLive = false
            session?.invalid = true
            session?.ended = reason
            endNotice = reason
            // The end is on disk before the token goes: a session file that could not be written
            // still holds the session as it was, and the token kept beside it makes the next
            // start hear the same answer again and finish this.
            let sessionSaved = saveSession()
            // The token goes to the vault (auth §7.8) and becomes the check credential (review
            // N15), planned by `AccountLifecycle` and executed synchronously with no suspension
            // point: sweep any older check first, keep the check, record the server's answer (`.abort`),
            // and delete `.session` only once the vault has recorded it and the session file saved.
            if let token, let raw = Base64URL.decode(token), let tokenID = AccountLifecycle.tokenID(of: raw) {
                let word = Self.word(error, bare: .cannotSay)
                MessagesEngine.$batchEpoch.withValue(nil) {
                    _ = runLifecycleSync(
                        .sessionEnded(tokenID: tokenID, word: word, sessionSaved: sessionSaved),
                        endedTokenRaw: raw
                    )
                }
            }
            token = nil
            stopLoops()
            emitAccount()
            notifyCountdownSignOut(accountTag: signOutTag)
        case "account_banned":
            // A fact newer than any status ask under way, each time the server says it: their
            // answers say nothing now.
            statusAsks &+= 1
            statusApplied = statusAsks
            guard session?.banned != true else {
                // A rule ask this refusal overtook is asked again: the ban shows its rule.
                if asksRule, session?.bannedRule == nil { Task { _ = try? await self.banRule() } }
                return
            }
            let computedTag = session.flatMap { ID16(uuidString: $0.accountID) }
                .flatMap { CountdownAccountTag.make(account: $0, readingFrom: config.secrets) }
            let signOutTag = (computedTag?.isEmpty == false) ? computedTag! : CountdownAccountEffectsStore.anyAccountSignOutTag
            try? countdownIntakeJournal?.markAllTapsLostSync(for: signOutTag, retiringEpoch: currentBatchEpoch)
            try? countdownEffectsStore.openSignOutSync(for: signOutTag)
            countdownWorkLive = false
            sessionEpoch += 1
            session?.banned = true
            saveSession()
            stopLoops()
            emitAccount()
            notifyCountdownSignOut(accountTag: signOutTag)
            if asksRule { Task { _ = try? await self.banRule() } }
        case "upgrade_required":
            // Kept: later events must not flip the screen back (account minors).
            guard !updateRequired else { return }
            updateRequired = true
            stopLoops()
            emitAccount()
        default: break
        }
    }

    /// The one owner of this device's ended tokens (auth §7.8).
    var vault: ResetProofVault { ResetProofVault(config.secrets) }

    /// What a `session_invalid` answer says of the token it refused (auth §7.8): a proof when
    /// the server says "proof" for the account it names (`device_replaced`), with when it ended
    /// the session; "cannot say" when the answer cannot be read, or says "proof" without whose or
    /// when (review rx-adv6); no proof when it
    /// gives another reason. A bare answer (no reason) is `bare`: from a request that met the end
    /// (it could not say), or the server's no when the token itself was asked about.
    static func word(_ error: APIError, bare: ResetProofVault.Word) -> ResetProofVault.Word {
        guard case .http(_, _, let body, _) = error else { return bare }
        struct Body: Decodable {
            let reason: String?
            let proof: Bool?
            let account: String?
            let endedMs: UInt64?
            enum CodingKeys: String, CodingKey { case reason, proof, account, endedMs = "ended_ms" }
        }
        guard let answer = try? JSONDecoder().decode(Body.self, from: body) else { return .cannotSay }
        if answer.proof == true {
            if answer.reason == MessagesSessionEnd.replaced.rawValue, let named = answer.account.flatMap(ID16.init(uuidString:)),
               let endedMs = answer.endedMs {
                return .proof(named, endedMs: endedMs)
            }
            return .cannotSay
        }
        return answer.reason == nil ? bare : .no
    }

    /// What this phone's files say of `raw` (`ResetProofVault.Holder`).
    func holder(for raw: Data) -> ResetProofVault.Holder {
        Self.holder(for: raw, session: session, item: try? config.secrets.read(.session))
    }

    /// The session's file, whether it names `raw`, and whether it names the token in the
    /// session's Keychain item (`item`; nil when there is none or the Keychain cannot say): only
    /// then does it say who is signed in here (inventory row T9).
    static func holder(for raw: Data, session: StoredSession?, item: Data?) -> ResetProofVault.Holder {
        guard let session else { return .none }
        let bound = session.tokenID
        return ResetProofVault.Holder(
            fileAccount: ID16(uuidString: session.accountID),
            fileNamesToken: bound != nil && PendingSignOuts.id(of: raw)?.hex == bound,
            fileNamesSignedIn: bound != nil && item.flatMap { PendingSignOuts.id(of: $0)?.hex } == bound
        )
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
        disarmServerTimeObserverForOutbox()
        cancelCountdownInFlightResetRetry(clearObligation: token == nil)
        visibleTask?.cancel()
        visibleTask = nil
        setConnection(.offline)
    }

    /// The error a seam method throws, after the session-wide effects. `used`: the token the
    /// failed call carried, when the caller did not go through `authed` (which checks it).
    func surfaced(_ error: any Error, token used: String? = nil, asksRule: Bool = true) -> MessagesError {
        handleSessionError(error, token: used, asksRule: asksRule)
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

    /// Any session's token, bound to this device or not, banned too: the routes that take one
    /// (Notices, `NeedBanOK`) answer every session of the account. A 401 ends the session here as
    /// for every call; nothing else does. A transport error comes back as it is, so the caller
    /// tells no connection (offline) from a timeout on a working one (try again).
    nonisolated func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let token = await sessionToken() else { throw MessagesError.notSignedIn }
        var request = request
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue(clientHeader, forHTTPHeaderField: "Plain-Client")
        let data: Data, response: HTTPURLResponse
        do {
            // Bounded (review 121-1): a body past it throws as it arrives, as a timeout does.
            (data, response) = try await config.transport.data(for: request, limit: FixedChoices.noticesAnswerBytes)
        } catch let error as URLError {
            throw error
        } catch {
            throw MessagesError.offline
        }
        if response.statusCode == 401 || response.statusCode == 426 {
            await handleSessionError(MessagesAPI.error(status: response.statusCode, data: data, response: response), token: token)
        }
        return (data, response)
    }

    private func sessionToken() async -> String? {
        await boot()
        guard let session, !session.invalid else { return nil }
        return token
    }

    private func boundToken() async -> String? {
        await boot()
        guard let session, session.enrolled, !session.invalid else { return nil }
        // A request bound to an account (comment mentions' post) is signed only as that one.
        if let bound = CommentRequestAccount.store, store.map(ObjectIdentifier.init) != bound { return nil }
        return token
    }
}

/// Where a round of `publishAll` is (its test hook).
enum PublishStage: Sendable { case beforeRead, afterRead }

/// Whether the running task is inside a round of `publishAll`.
enum PublishRound {
    @TaskLocal static var inside = false
}

/// Lock-free counter of non-nil `attachCountdownEffects` hops in flight from `MessagesService`,
/// so the main thread takes no lock while `MessagesEngine` knows an attach is in progress (I1 #2).
final class CountdownAttachCounter: Sendable {
    private let count = Atomic<Int>(0)
    func increment() { _ = count.wrappingAdd(1, ordering: .acquiringAndReleasing) }
    func decrement() { _ = count.wrappingSubtract(1, ordering: .acquiringAndReleasing) }
    var isNonZero: Bool { count.load(ordering: .acquiring) > 0 }
}

/// Engine gate IDs currently held by the running task, so nested lifecycle runs on the same
/// engine proceed inside the same turn without deadlocking.
enum LifecycleGateContext {
    @TaskLocal static var heldEngines: Set<UUID> = []
}
