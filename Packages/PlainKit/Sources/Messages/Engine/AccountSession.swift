import Foundation
import MessagesCore
import PlainSQLite
import Synchronization

/// Identifies one `AccountSession` of one `MessagesEngine` instance.
struct SessionKey: Sendable, Hashable {
    let engine: UUID
    let generation: UInt64
}

/// Thrown inside a `SessionStore` closure when the session's lease has been revoked.
struct StoreRetired: Error {}

/// Revocable gate checked inside every `SessionStore` database closure.
final class StoreLease: Sendable {
    private let open = Mutex(true)

    var isOpen: Bool { open.withLock { $0 } }

    func revoke() { open.withLock { $0 = false } }
}

/// A `MessagesStore` gated by a per-session lease checked inside each database closure.
struct SessionStore: Sendable {
    let base: MessagesStore
    let lease: StoreLease

    init(base: MessagesStore, lease: StoreLease = StoreLease()) {
        self.base = base
        self.lease = lease
    }

    var directory: URL? { base.directory }

    func read<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        let lease = self.lease
        return try await base.read { db in
            guard lease.isOpen else { throw StoreRetired() }
            return try body(db)
        }
    }

    func write<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        let lease = self.lease
        return try await base.write { db in
            guard lease.isOpen else { throw StoreRetired() }
            return try body(db)
        }
    }

    /// A write whose failure is reported (`WriteFailures`, under `site`) and then passed up.
    func write<T: Sendable>(_ site: StaticString, _ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        let lease = self.lease
        return try await base.write(site) { db in
            guard lease.isOpen else { throw StoreRetired() }
            return try body(db)
        }
    }

    /// A best-effort write: nil when it failed, and the failure is reported under `site`.
    @discardableResult
    func attempt<T: Sendable>(_ site: StaticString, _ body: @escaping @Sendable (Database) throws -> T) async -> T? {
        let lease = self.lease
        return await base.attempt(site) { db in
            guard lease.isOpen else { throw StoreRetired() }
            return try body(db)
        }
    }

    /// `attempt`, but a failure comes back as the error (reported under `site` as well).
    func attemptReporting<T: Sendable>(_ site: StaticString, _ body: @escaping @Sendable (Database) throws -> T) async -> Result<T, any Error> {
        let lease = self.lease
        return await base.attemptReporting(site) { db in
            guard lease.isOpen else { throw StoreRetired() }
            return try body(db)
        }
    }

    /// Waits for every write already queued on the underlying writer to finish or throw.
    func barrier() async {
        _ = try? await base.write { _ in }
    }

    func close() { base.close() }

    func sameBase(_ other: SessionStore?) -> Bool {
        guard let other else { return false }
        return base === other.base
    }

    func sameLease(_ other: SessionStore?) -> Bool {
        guard let other else { return false }
        return base === other.base && lease === other.lease
    }
}

/// Session-owned, Mutex-guarded state machine for in-flight sends before their database rows
/// commit (C1/A1, C6). Owned once per `AccountSession` so registering a send synchronously before
/// its first suspension adds zero per-message heap allocations while atomically arbitrating
/// cancellation on the engine actor against commit-claim inside SQLite's writer transaction.
final class PendingAdmissions: Sendable {
    enum State: Equatable, Sendable {
        case pending
        case cancelled
        case committing(cancelRequested: Bool)
        case committed
    }

    private struct Entry: Sendable {
        let token: UInt64
        let conversation: ID16
        var state: State
    }

    private struct Storage: Sendable {
        var nextToken: UInt64 = 0
        var entries: [ID16: Entry] = [:]
        /// Delete or Undo Send that came for a send not registered yet: the service's save task
        /// had not reached the engine (feedback, "Delete or Undo pressed before a new send
        /// reaches the engine"). The send that registers next under that id starts cancelled.
        /// Kept `earlyCancelLife` at most, and `earlyCancelLimit` of them.
        var early: [ID16: (conversation: ID16, at: UInt64)] = [:]
    }

    /// How long an early cancel waits for its send: the save task reaches the engine within a
    /// turn or two; a minute covers a slow boot (the send registers before it waits for boot).
    static let earlyCancelLife: UInt64 = 60_000_000_000
    static let earlyCancelLimit = 32

    private let storage = Mutex(Storage())

    /// Zero-allocation value handle identifying one registered admission.
    struct Handle: Sendable {
        let table: PendingAdmissions
        let client: ID16
        let conversation: ID16
        let token: UInt64

        /// True only when cancellation won before commit was claimed (or the entry was retired).
        var isCancelled: Bool { table.isCancelled(client, token: token) }

        /// True once `claimCommit()` has transitioned this admission to `.committing` or `.committed`.
        var hasClaimedCommit: Bool { table.hasClaimedCommit(client, token: token) }

        /// Called inside the database transaction as the last step before mutating/inserting rows.
        /// Transitions `.pending` -> `.committing` and returns `true`; returns `false` if
        /// cancellation already won, so the transaction aborts/rolls back without committing.
        func claimCommit() -> Bool { table.claimCommit(client, token: token) }

        /// Transitions `.committing` -> `.committed` after commit, returning whether an Undo/Delete
        /// arrived after `claimCommit()` (and is running through the durable committed-message path).
        @discardableResult
        func finishCommit() -> Bool { table.finishCommit(client, token: token) }

        /// Removes this admission entry when the send finishes or exits early.
        func unregister() { table.unregister(client, token: token) }
    }

    var count: Int { storage.withLock { $0.entries.count } }

    var cancelledCount: Int {
        storage.withLock { $0.entries.values.filter { $0.state == .cancelled }.count }
    }

    /// Synchronously registers an in-flight send before its first suspension point.
    func register(client: ID16, conversation: ID16) -> Handle {
        let token = storage.withLock { s -> UInt64 in
            s.nextToken &+= 1
            let token = s.nextToken
            var state = State.pending
            if let early = s.early.removeValue(forKey: client), early.conversation == conversation,
               DispatchTime.now().uptimeNanoseconds &- early.at < Self.earlyCancelLife {
                state = .cancelled
            }
            s.entries[client] = Entry(token: token, conversation: conversation, state: state)
            return token
        }
        return Handle(table: self, client: client, conversation: conversation, token: token)
    }

    func isCancelled(_ client: ID16, token: UInt64) -> Bool {
        storage.withLock { s in
            guard let entry = s.entries[client], entry.token == token else { return true }
            return entry.state == .cancelled
        }
    }

    func hasClaimedCommit(_ client: ID16, token: UInt64) -> Bool {
        storage.withLock { s in
            guard let entry = s.entries[client], entry.token == token else { return false }
            switch entry.state {
            case .committing, .committed: return true
            case .pending, .cancelled: return false
            }
        }
    }

    /// Attempts to cancel a registered send in `conversation` before commit. Returns `true` only
    /// when cancellation won (or already won) before the writer claimed commit; returns `false`
    /// when no matching entry exists or once the writer entered `.committing` / `.committed`,
    /// signalling Undo/Delete to run the normal durable committed-message path instead.
    ///
    /// With no entry it still returns `false` (the durable path runs: the message may be stored
    /// already), and remembers the cancel for a send of that id that registers soon after.
    func cancel(client: ID16, conversation: ID16) -> Bool {
        storage.withLock { s in
            guard var entry = s.entries[client] else {
                let now = DispatchTime.now().uptimeNanoseconds
                s.early = s.early.filter { now &- $0.value.at < Self.earlyCancelLife }
                if s.early.count >= Self.earlyCancelLimit, let oldest = s.early.min(by: { $0.value.at < $1.value.at }) {
                    s.early.removeValue(forKey: oldest.key)
                }
                s.early[client] = (conversation, now)
                return false
            }
            guard entry.conversation == conversation else { return false }
            switch entry.state {
            case .pending:
                entry.state = .cancelled
                s.entries[client] = entry
                return true
            case .cancelled:
                return true
            case .committing:
                entry.state = .committing(cancelRequested: true)
                s.entries[client] = entry
                return false
            case .committed:
                return false
            }
        }
    }

    func claimCommit(_ client: ID16, token: UInt64) -> Bool {
        storage.withLock { s in
            guard var entry = s.entries[client], entry.token == token, entry.state == .pending else { return false }
            entry.state = .committing(cancelRequested: false)
            s.entries[client] = entry
            return true
        }
    }

    func finishCommit(_ client: ID16, token: UInt64) -> Bool {
        storage.withLock { s in
            guard var entry = s.entries[client], entry.token == token else { return false }
            switch entry.state {
            case .committing(let cancelRequested):
                entry.state = .committed
                s.entries[client] = entry
                return cancelRequested
            case .committed, .pending, .cancelled:
                return false
            }
        }
    }

    func unregister(_ client: ID16, token: UInt64) {
        storage.withLock { s in
            if s.entries[client]?.token == token {
                s.entries.removeValue(forKey: client)
            }
        }
    }

    /// Marks every pending admission cancelled and clears the table when the session retires.
    func retireAll() {
        storage.withLock { s in
            for (client, var entry) in s.entries where entry.state == .pending {
                entry.state = .cancelled
                s.entries[client] = entry
            }
            s.entries.removeAll()
            s.early.removeAll()
        }
    }
}

/// All per-account state of `MessagesEngine`, replaced as a whole on sign-in, erase, session end
/// and account switch. Not `Sendable`: created, held and retired only by the engine actor.
final class AccountSession {
    let key: SessionKey
    private(set) var live = true

    var stored: StoredSession?
    var token: String?
    /// The account status asks, numbered, and the newest whose answer applied: an older answer
    /// arriving after it says nothing (two asks at once, an activation's, a push's or the
    /// stream's, can land in either order), while an answer is never lost to a newer ask that
    /// failed.
    var statusAsks = 0
    var statusApplied = 0

    /// Why a session is asking `/v1/account/status` to resolve a revocation.
    enum Trigger: Equatable, Sendable {
        case bare401
        case revokedStream
    }

    /// Status-resolution state for this session (design §6, C2/A4).
    enum Revocation: Equatable, Sendable {
        case none
        case asking(seq: UInt64, failures: Int, Trigger)
        case owed(seq: UInt64, failures: Int, Trigger)

        var seq: UInt64? {
            switch self {
            case .none: nil
            case .asking(let seq, _, _), .owed(let seq, _, _): seq
            }
        }

        var trigger: Trigger? {
            switch self {
            case .none: nil
            case .asking(_, _, let trigger), .owed(_, _, let trigger): trigger
            }
        }
    }

    /// Result of one single-flight revocation ask task, carrying the obligation sequence for which
    /// an inconclusive failure already scheduled a retry (C2/A4) or which earned `.confirmedActive`
    /// (C1).
    struct RevocationTaskResult: Equatable, Sendable {
        let outcome: MessagesEngine.RevocationOutcome
        let scheduledRetryForSeq: UInt64?
        let confirmedSeq: UInt64?

        init(
            outcome: MessagesEngine.RevocationOutcome,
            scheduledRetryForSeq: UInt64?,
            confirmedSeq: UInt64? = nil
        ) {
            self.outcome = outcome
            self.scheduledRetryForSeq = scheduledRetryForSeq
            self.confirmedSeq = confirmedSeq
        }
    }

    /// Monotonic sequence number for revocation obligations on this session (C2/A4).
    var revocationSeq: UInt64 = 0
    /// Highest obligation sequence superseded by a live HTTP 200 stream connect or applied status.
    var revocationClearedThrough: UInt64 = 0
    /// Highest obligation sequence proven live by an HTTP 200 stream connect from the current run.
    var streamConfirmedThrough: UInt64 = 0
    var revocation: Revocation = .none
    var revocationTask: (seq: UInt64, task: Task<RevocationTaskResult, Never>)?
    var revocationRetry: (seq: UInt64, task: Task<Void, Never>)?
    var store: SessionStore?
    /// Stores opened during boot or enrollment before being installed on `store`; closed on retire.
    var provisionalStores: [MessagesStore] = []
    var deviceKey: DeviceKey?
    var own: OwnIdentity?
    /// The session file generation last written for this signed-in session (`writeSessionFile`).
    var sharedGeneration: UInt64?

    // Protocol state, cached from the store.
    /// The pins. Read anywhere; only `MessagesEngine+TrustDecide.swift` changes one.
    var trust = TrustCache()
    /// A decision about pins is under way, and the ones waiting for their turn.
    var isDecidingTrust = false
    var trustTurns: [CheckedContinuation<Void, Never>] = []
    /// The newest settings record from the server, until the store has it.
    let seenBox = SeenSettingsBox()
    var seenSettings: SeenSettings? { get { seenBox.value } set { seenBox.value = newValue } }
    var chains: [ID16: MembershipChain] = [:]

    // Writes the disk refused, tried again later (`MessagesEngine+OwedWrites`).
    /// The last draft of a conversation, until the store has it.
    var unsavedDrafts: [String: MessagesEngine.UnsavedDraft] = [:]
    /// Counts draft writes, and names each conversation's newest: a failed one is kept only while
    /// nothing newer came.
    var draftWrites = 0
    var newestDraftWrite = NewestWrites<String>()
    /// Sends and replies under way that take a conversation's draft: no retry writes it meanwhile.
    var draftsTaken: [String: Int] = [:]
    /// Counts the times Read Receipts was turned off (`silencePendingReads`).
    var readsSilenced = 0
    /// Announcements running, and how many times one came to be owed: one that ends well clears
    /// the debt only when none was added while it ran.
    var profileAnnouncing = 0
    var profileDebts = 0
    /// Profile photos uploaded for a conversation whose write then failed, so the next try does
    /// not upload again.
    var profilePhotoUploaded: [ID16: (hash: Bytes32, uploaded: MessagesEngine.Uploaded)] = [:]
    var owedWritesRetry: Task<Void, Never>?
    var owedWriteTries = 0

    /// The prekeys last fetched for an account's devices, and when.
    var offered: [ID16: (at: UInt64, devices: [ID16: AudiencePlanner.Offered])] = [:]

    // Loops.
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
    /// The conversations on screen (two windows, a pane and a held notice), the last shown last.
    var visibleConversations: [ID16] = []
    /// The newest word on each conversation's place on screen (`setVisible`): an older one that
    /// comes after it changes nothing.
    var visibleOrder: [ID16: Int] = [:]
    /// Conversations whose read the disk refused: marked again while they show.
    var readOwed: Set<ID16> = []
    /// What the last snapshot written for the extensions was made from (its trust generation,
    /// the conversations' order, the blocks); nil writes the next one whatever it holds.
    var snapshotInputs: SnapshotInputs?
    /// The queue batch being processed; the next waits for it.
    var processGate: Task<Void, Never>?
    /// Delivered receipts waiting for the end of a queue batch: (conversation, sender) to client ids.
    var pendingDelivered: [ID16: [ID16: [ID16]]] = [:]
    /// Read receipts for messages that landed in the conversation on screen, flushed with the
    /// delivered ones: (conversation, sender) to client ids (review N2).
    var pendingRead: [ID16: [ID16: [MessagesEngine.ReadTarget]]] = [:]
    /// One outbox drain at a time: the active loop's and a background send's never interleave.
    var draining = false
    var drainAgain = false
    /// A send's answer could not be stored: the outbox rests for `messagesWriteRetryDelay`
    /// before it looks again, for every caller (the active loop and a background send alike), so
    /// the same item is never posted again and again while writes fail.
    var outboxResting = false
    /// Bounded-backoff retry wake for a countdown action held by a transient store write failure
    /// (`checkCountdownDispatch` / `markCountdownActionInFlight`).
    var countdownHoldRetryTask: Task<Void, Never>?
    var countdownHoldRetryAttempts = 0
    var countdownHoldRetryRun = 0
    /// True once a write-failure hold occurs until the countdown action leaves `.queued` (marked
    /// `.inFlight`, dropped, or confirmed absent on a clean non-skipped drain) or the session
    /// retires. Prevents losing a retry when `active`, `outboxWake`, `outboxResting`,
    /// `skipCountdownActions`, or dispatch gates momentarily prevent dispatch.
    var countdownHoldRetryOwed = false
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
    /// Card pictures waiting to be tried again after a passing failure, by message row: the tries
    /// so far and the wait's task (nil: waiting for the network or Plain to come back). Each
    /// picture has this one owner of its retries (`scheduleCardImageRetry`).
    var cardImageRetries: [Int64: CardImageRetry] = [:]
    /// When the last connect tried the waiting card pictures (`retryWaitingCardImages`).
    var cardImageConnectTryAt: UInt64 = 0
    /// Attachment rows waiting for a download slot, in order (S12.3: at most 3 at once).
    var loadQueue: [Int64] = []
    /// Large videos that load only because their chat is open, by attachment row, with that chat:
    /// they stop when it is left (`syncOpenChatLoads`).
    var openChatLoads: [Int64: ID16] = [:]
    /// Of those, the ones told to stop whose task has not ended yet: none starts again before.
    var stoppingLoads: Set<Int64> = []
    /// Of those, the ones tapped meanwhile: they start again once their task has ended.
    var askedLoads: Set<Int64> = []
    /// Messages whose upload iOS cut short: they wait for Plain's return (`retryLater`).
    var cutUploads: Set<Int64> = []
    /// The next retry's wake, when one is set.
    var transferWake: Task<Void, Never>?
    var transferWakeAt: UInt64 = .max
    /// The last fraction sent for each message, so progress is sent only when it moves.
    var transferShown: [String: Double] = [:]
    /// Sends staging or committing their rows, by message client id.
    let pendingAdmissions = PendingAdmissions()
    /// Per-session staging folder (`scratch/staging-<generation>`), created lazily and removed on retire.
    var stagingFolder: URL?
    /// Rows a previous run left mid-transfer were reset (once a launch).
    var transfersRecovered = false

    // Share profile.
    var liveCodes: [(n: String, issued: ContinuousClock.Instant)] = []
    /// People Nearby's meet codes for this phone's published ids: recognized, never consumed
    /// (several people nearby may add the same phone).
    var nearbyCodes: [(n: String, issued: ContinuousClock.Instant)] = []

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
    /// The photos last published to the interface, by account id.
    var photosPublished: [String: ProfilePhotoFile]?
    /// When the last pass over expiring and owed photos ran.
    var photoCheckAt: UInt64?

    // Account data (docs/messages-account-data.md): the keys, the settings record as last
    // applied, and the loops that keep the settings and the history log in step.
    var dataKeys: AccountData.Keys?
    /// Cached account key for this session's account (invalidated on key change, join, replace,
    /// sign-out, account switch, or reset) so applying messages avoids per-message Keychain XPC.
    var cachedAccountKey: (account: ID16, key: AccountKey)?
    /// Cached active private prekeys for this device (invalidated on prekey deletion, rotation,
    /// sign-out, account switch, or reset) so opening envelopes avoids per-envelope Keychain XPC.
    var prekeyCache: [ID16: PrekeyPrivate] = [:]
    var lastSettings: [String: Any]?
    /// The store's reaction-uses revision of the quick rows last published
    /// (`MessagesEngine.emitQuickReactions`).
    var quickReactionsRevision: UInt64 = 0
    /// The newest gallery pin time this session gave (`MessagesEngine.nextGalleryPinMs`).
    var lastGalleryPinMs: UInt64 = 0
    var settingsSyncing = false
    var settingsAgain = false
    /// Settings passes started, and the calls waiting for a pass that began after them
    /// (`syncSettings`), each told whether that pass read the record.
    var settingsPasses: UInt64 = 0
    var settingsWaiters: [(pass: UInt64, done: CheckedContinuation<Bool, Never>)] = []
    /// A reapply of the last record asked for (`reapplySettings`), and the calls waiting for it.
    var settingsReapply = false
    var reapplyWaiters: [CheckedContinuation<Void, Never>] = []
    var historyFlushing = false
    var historyFlushAgain = false
    var historyFlushForceAgain = false
    var historyFlushSessionLeftoversAgain = false
    /// Flush passes started, and the calls waiting for a pass to end (`flushHistory`).
    var historyFlushPasses: UInt64 = 0
    var historyFlushWaiters: [(pass: UInt64, done: CheckedContinuation<Void, Never>)] = []
    var historyReading = false
    var historyReadAgain = false
    /// Read passes started, and the calls waiting for a pass to end (`readHistory`).
    var historyReadPasses: UInt64 = 0
    var historyReadWaiters: [(pass: UInt64, done: CheckedContinuation<Bool, Never>)] = []
    /// Failed history writes in a row, and whether this session gave up on them (`HistoryRetry`).
    var historyRetry = HistoryRetry()
    /// History reads the server refused as too many, and the one retry waiting (`HistoryReadLimit`).
    var historyReadLimit = HistoryReadLimit()
    /// An upload waits out `historyUploadDelay`; batches meanwhile join it.
    var historyFlushScheduled = false
    /// Senders whose device lists one history pass already fetched again (review N7).
    var historyRefreshed: Set<ID16> = []

    // Sign-in and enrollment in progress.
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
    /// Delete Account is running on this phone.
    var deletingAccount = false
    /// Counts block changes (Block, Unblock, a `block` row): a block list read meanwhile is read
    /// again (`syncBlocks`).
    var blockChanges = 0
    /// Block or Unblock calls under way: a list read during one may be older than its change.
    var blocksInFlight = 0
    /// Blocks of Plain Team under way on this phone: a body to it the server answers meanwhile
    /// may have been dropped by the block, so it is settled as refused (`settle`).
    var teamBlocksInFlight = 0
    /// A block list sync is running (`syncBlocks`): one at a time, because an older list applied
    /// after a newer sync saved the restore mark would delete a block that went back up. A sync
    /// asked for meanwhile (`blocksSyncAgain`) runs when it ends.
    var blocksSync: Task<Bool, Never>?
    var blocksSyncAgain = false
    /// The session file holds `blocksSyncOwed` as it is now: the last write of it held.
    var blocksOwedSaved = true
    var blocksRetry: Task<Void, Never>?
    /// The prekey upkeep is running: one at a time (a second would take the first's new keys
    /// for orphans).
    var prekeyUpkeep = false
    /// The last share-profile check, held until its `add` (share-profile §3 "Staging").
    var staged: [String: MessagesEngine.StagedCheck] = [:]
    /// The checks an Add is acting on: a second tap does not act twice.
    var addsUnderWay: Set<String> = []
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
    /// Posts of a comment under way now, by comment id: a reconcile never asks about one.
    var commentPostsInFlight: [String: Int] = [:]
    /// Deletes within the window under way now, by comment id: a settle never repeats one.
    var commentDeletesInFlight: Set<String> = []
    /// The one Delete of each comment under way (a sheet's or the upkeep's), by comment id:
    /// another tap of Delete on the same comment (a second sheet) joins it, and the upkeep
    /// leaves it alone, so two requests never settle one row against each other.
    var commentDeleteTasks: [String: (run: Int, task: Task<CommentDeleteOutcome, Never>)] = [:]
    var commentDeleteRun = 0
    /// Which publication of the pending Deletes is the latest: an older read that comes back
    /// later, or one begun before a Sign Out, is never emitted.
    var commentsDeletingGeneration = 0
    /// The pending Deletes last published, with the store they were read from.
    var commentsDeletingKnown: (store: MessagesStore, ids: Set<UUID>)?
    /// The last read of the pending Deletes failed: the upkeep reads and publishes them again.
    var commentsDeletingStale = false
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
    var commentUpkeepRunning = false

    init(key: SessionKey) {
        self.key = key
    }

    /// The same account goes on with the same store: what that store does not have yet goes with
    /// it, and is written again at the next connect.
    func carryOwedWrites(from old: AccountSession) {
        unsavedDrafts = old.unsavedDrafts
        draftWrites = old.draftWrites
        newestDraftWrite = old.newestDraftWrite
        pendingDelivered = old.pendingDelivered
        pendingRead = old.pendingRead
        trust = old.trust.owed()
        seenSettings = old.seenSettings
    }

    /// Throws `.notSignedIn` when this session has been retired.
    func checkLive() throws {
        guard live else { throw MessagesError.notSignedIn }
    }

    /// Ends this session: cancels its tasks, resumes every waiter once, revokes its store lease,
    /// closes provisional stores and clears credentials. Does not close `store.base`.
    func retire() {
        live = false

        streamTask?.cancel()
        streamTask = nil
        revocationRetry?.task.cancel()
        revocationRetry = nil
        revocationTask?.task.cancel()
        revocationTask = nil
        revocation = .none
        outboxTask?.cancel()
        outboxTask = nil
        countdownHoldRetryRun &+= 1
        countdownHoldRetryTask?.cancel()
        countdownHoldRetryTask = nil
        countdownHoldRetryAttempts = 0
        countdownHoldRetryOwed = false
        visibleTask?.cancel()
        visibleTask = nil
        enrollRetry?.cancel()
        enrollRetry = nil
        keyWatch?.cancel()
        keyWatch = nil
        blocksRetry?.cancel()
        blocksRetry = nil
        blocksSync?.cancel()
        blocksSync = nil
        owedWritesRetry?.cancel()
        owedWritesRetry = nil
        publishPump?.cancel()
        publishPump = nil
        transferWake?.cancel()
        transferWake = nil
        typingExpiry?.cancel()
        typingExpiry = nil
        for task in uploadTasks.values { task.cancel() }
        uploadTasks = [:]
        for entry in loadTasks.values { entry.task.cancel() }
        loadTasks = [:]
        openChatLoads = [:]
        stoppingLoads = []
        askedLoads = []
        cutUploads = []
        for entry in cardImageRetries.values { entry.task?.cancel() }
        cardImageRetries = [:]
        pendingAdmissions.retireAll()
        transferShown = [:]
        for task in listHistoryFetches.values { task.cancel() }
        listHistoryFetches = [:]
        joins.task?.cancel()
        joins.task = nil
        joins.pendingExpiry?.cancel()
        joins.pendingExpiry = nil
        commentUpkeepTask?.cancel()
        commentUpkeepTask = nil
        commentDeleteTasks = [:]
        commentsDeletingKnown = nil

        outboxWake?.finish()
        outboxWake = nil

        let publish = publishWaiters
        publishWaiters = []
        for waiter in publish { waiter.done.resume() }

        let settings = settingsWaiters
        settingsWaiters = []
        for waiter in settings { waiter.done.resume(returning: false) }
        let reapply = reapplyWaiters
        reapplyWaiters = []
        for waiter in reapply { waiter.resume() }

        let flush = historyFlushWaiters
        historyFlushWaiters = []
        for waiter in flush { waiter.done.resume() }

        let read = historyReadWaiters
        historyReadWaiters = []
        for waiter in read { waiter.done.resume(returning: false) }

        store?.lease.revoke()
        if let staging = stagingFolder {
            stagingFolder = nil
            try? FileManager.default.removeItem(at: staging)
        }

        let provisional = provisionalStores
        provisionalStores = []
        for opened in provisional { opened.close() }

        token = nil
        own = nil
        sharedGeneration = nil
        deviceKey = nil
        dataKeys = nil
        cachedAccountKey = nil
        prekeyCache = [:]
        store = nil
    }
}

/// A card picture's retries after passing failures (`MessagesEngine.scheduleCardImageRetry`): for
/// one picture (its server id: an edit's new picture starts over), the tries so far, the earliest
/// next try (a 429's Retry-After holds even across a connect) and the wait's task (nil: waiting
/// for the next connect).
struct CardImageRetry {
    var serverID: String
    var attempts: Int
    var notBeforeMs: UInt64
    var task: Task<Void, Never>?
}

