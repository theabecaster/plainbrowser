import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite
import Synchronization

struct SessionKey: Sendable, Hashable {
    let engine: UUID
    let generation: UInt64
}

/// Thrown inside a `SessionStore` closure when the lease has been revoked.
struct StoreRetired: Error {}

/// Checked inside every `SessionStore` database closure.
final class StoreLease: Sendable {
    private let open = Mutex(true)

    var isOpen: Bool { open.withLock { $0 } }

    func revoke() { open.withLock { $0 = false } }
}

/// Gated by a per-session lease checked inside each database closure.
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

    /// A failure is reported (`WriteFailures`, under `site`) and then passed up.
    func write<T: Sendable>(_ site: StaticString, _ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        let lease = self.lease
        return try await base.write(site) { db in
            guard lease.isOpen else { throw StoreRetired() }
            return try body(db)
        }
    }

    /// Nil when it failed; the failure is reported under `site`.
    @discardableResult
    func attempt<T: Sendable>(_ site: StaticString, _ body: @escaping @Sendable (Database) throws -> T) async -> T? {
        let lease = self.lease
        return await base.attempt(site) { db in
            guard lease.isOpen else { throw StoreRetired() }
            return try body(db)
        }
    }

    /// The failure comes back as the error, reported under `site` as well.
    func attemptReporting<T: Sendable>(_ site: StaticString, _ body: @escaping @Sendable (Database) throws -> T) async -> Result<T, any Error> {
        let lease = self.lease
        return await base.attemptReporting(site) { db in
            guard lease.isOpen else { throw StoreRetired() }
            return try body(db)
        }
    }

    /// False while a reader still needs the log file.
    func wipeLog() async -> Bool { lease.isOpen ? await base.wipeLog() : true }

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

/// The sends in flight before their database rows commit: decides, under one lock, between a cancel
/// on the engine actor and the commit claim inside SQLite's write transaction.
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
        /// A Delete or Undo Send that came before its send registered: the send that registers next
        /// under that id starts cancelled.
        var early: [ID16: (conversation: ID16, at: UInt64)] = [:]
    }

    /// ns. Usually a turn or two; a minute covers a slow boot (the send registers before it waits
    /// for boot).
    static let earlyCancelLife: UInt64 = 60_000_000_000
    static let earlyCancelLimit = 32

    private let storage = Mutex(Storage())

    struct Handle: Sendable {
        let table: PendingAdmissions
        let client: ID16
        let conversation: ID16
        let token: UInt64

        /// The cancel won before the commit was claimed (or the entry was retired).
        var isCancelled: Bool { table.isCancelled(client, token: token) }

        /// This admission is `.committing` or `.committed`.
        var hasClaimedCommit: Bool { table.hasClaimedCommit(client, token: token) }

        /// Called in the database transaction, just before the rows are written. False if a cancel
        /// already won, so the transaction rolls back.
        func claimCommit() -> Bool { table.claimCommit(client, token: token) }

        /// After the commit. Returns whether an Undo or Delete came after `claimCommit()` (it runs
        /// through the committed-message path).
        @discardableResult
        func finishCommit() -> Bool { table.finishCommit(client, token: token) }

        /// When the send finishes or exits early.
        func unregister() { table.unregister(client, token: token) }
    }

    var count: Int { storage.withLock { $0.entries.count } }

    var cancelledCount: Int {
        storage.withLock { $0.entries.values.filter { $0.state == .cancelled }.count }
    }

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

    /// True only when the cancel won before the writer claimed the commit; otherwise Undo or Delete
    /// takes the committed-message path. With no entry the message may be stored already or not
    /// registered yet, so the cancel is remembered for a send of that id that registers soon after.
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
/// and account switch. Not `Sendable`: only the engine actor holds it.
final class AccountSession {
    let key: SessionKey
    private(set) var live = true

    var stored: StoredSession?
    var token: String? { didSet { reach.token = token } }
    /// Whether its requests get an answer.
    let reach = ServerReach()
    /// Status asks are numbered, with the newest whose answer applied: an older answer arriving
    /// after it says nothing, while an answer is never lost to a newer ask that failed.
    var statusAsks = 0
    var statusApplied = 0

    /// Why `/v1/account/status` is asked.
    enum Trigger: Equatable, Sendable {
        case bare401
        case revokedStream
    }

    /// Whether the server may have ended this session.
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

    /// With the obligation it already scheduled a retry for (an inconclusive failure) or found
    /// `.confirmedActive`.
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

    /// Numbers the revocation obligations of this session.
    var revocationSeq: UInt64 = 0
    /// The newest obligation settled by a live stream connect or an applied status.
    var revocationClearedThrough: UInt64 = 0
    /// The newest obligation proven live by a stream connect of the current run.
    var streamConfirmedThrough: UInt64 = 0
    var revocation: Revocation = .none
    var revocationTask: (seq: UInt64, task: Task<RevocationTaskResult, Never>)?
    var revocationRetry: (seq: UInt64, task: Task<Void, Never>)?
    var store: SessionStore?
    /// Opened during boot or enrollment, before one is installed on `store`; closed on retire.
    var provisionalStores: [MessagesStore] = []
    var deviceKey: DeviceKey?
    var own: OwnIdentity?
    var sharedGeneration: UInt64?

    // Protocol state, cached from the store.
    /// Only `MessagesEngine+TrustDecide.swift` changes one.
    var trust = TrustCache()
    var isDecidingTrust = false
    var trustTurns: [CheckedContinuation<Void, Never>] = []
    /// The newest settings record from the server, until the store has it.
    let seenBox = SeenSettingsBox()
    var seenSettings: SeenSettings? { get { seenBox.value } set { seenBox.value = newValue } }
    var chains: [ID16: MembershipChain] = [:]
    /// What the server said about the commits up to a version that a waiting envelope names
    /// (`chainAhead`): each version is asked for once.
    var commitsAhead: [ID16: (through: UInt64, commits: [MembershipChain.Fetched])] = [:]

    // Writes the disk refused, tried again later (`MessagesEngine+OwedWrites`).
    /// The last draft of a conversation, until the store has it.
    var unsavedDrafts: [String: MessagesEngine.UnsavedDraft] = [:]
    /// Names each conversation's newest draft write: a failed one is kept only while nothing newer
    /// came.
    var draftWrites = 0
    var newestDraftWrite = NewestWrites<String>()
    /// Sends and replies under way that take a conversation's draft: no retry writes it meanwhile.
    var draftsTaken: [String: Int] = [:]
    /// Counts the times Read Receipts was turned off (`silencePendingReads`).
    var readsSilenced = 0
    /// How many times an announcement came to be owed: one that ends well clears the debt only when
    /// none was added while it ran.
    var profileAnnouncing = 0
    var profileDebts = 0
    /// Uploaded for a conversation whose write then failed, so the next try does not upload again.
    var profilePhotoUploaded: [ID16: (hash: Bytes32, uploaded: MessagesEngine.Uploaded)] = [:]
    var owedWritesRetry: Task<Void, Never>?
    var owedWriteTries = 0

    /// Accounts with a copy that found no device to go to (`SendOutcome.reachesNobody`), and when
    /// its newest try was made. Nil until the store is read, and again after each such try, which
    /// `unreachedTries` counts.
    var unreached: [ID16: UInt64]?
    var unreachedTries = 0
    /// The tries that a look at someone's devices made since a copy last reached them, and when the last
    /// one was. `isOwed`: a look in the rest after it found a device.
    struct CopyRest {
        var tries: Int
        var at: UInt64
        var isOwed = false
        var end: Task<Void, Never>?
    }
    var copyRests: [ID16: CopyRest] = [:]
    /// Whether a chat of two may wait for its friend (`MessagesEngine+FriendAway`): true until a look finds
    /// none, so a sign costs nothing when nobody is waited for. `friendWaits` counts new ones.
    var mayHaveFriendWaits = true
    var friendWaits = 0
    /// Who may be back since the last look: `known`, by devices just read; `asked`, by a sign.
    var friendSigns: (known: Set<ID16>, asked: Set<ID16>, everyone: Bool) = ([], [], false)
    /// When each friend's devices were last asked for.
    var friendLooked: [ID16: UInt64] = [:]
    var friendLooking = false
    var friendLookAgain = false
    var friendTimer: Task<Void, Never>?
    /// The look for messages to ask for again that comes next (`askSoon`).
    var asking: Task<Void, Never>?
    /// Counts the signs that there may be one.
    var failuresToAsk = 0
    /// Whether someone may wait for a message sent again: true until a look finds nobody.
    var answersMayWait = true
    /// The next answer goes no earlier.
    var nextAnswerAt: UInt64 = 0
    /// The prekeys last fetched for an account's devices, and when.
    var offered: [ID16: (at: UInt64, devices: [ID16: AudiencePlanner.Offered])] = [:]
    /// The newest ask for an account's devices whose answer was taken (`askForDevices`). It stays when
    /// `offered` is forgotten: an older answer is no fresher then.
    var devicesTaken: [ID16: Int] = [:]

    var streamTask: Task<Void, Never>?
    /// Which `runStream` owns `streamTask`: a cancelled run that ends after a new one started never
    /// clears the new one's handle or connection state.
    var streamRun = 0
    var outboxTask: Task<Void, Never>?
    var outboxWake: AsyncStream<Void>.Continuation?
    /// Watches for a network path that came back or changed, beside the loops.
    var pathTask: Task<Void, Never>?
    /// Right before the last request the outbox made for the send under way.
    private(set) var tryStart: ServerReach.Mark?
    func startTry() { tryStart = reach.mark }
    /// The time each send was last brought forward to, by client id (`serverReturned`).
    var broughtForward: [ID16: UInt64] = [:]
    /// A reconnect does not start a second `flushReports`.
    var flushingReports = false
    /// The sheet's send and a flush never post the same report.
    var reportsInFlight: Set<ID16> = []
    var visibleTask: Task<Void, Never>?
    /// Two windows, a pane and a held notice; the last shown last.
    var visibleConversations: [ID16] = []
    /// An older `setVisible` that comes after a newer one changes nothing.
    var visibleOrder: [ID16: Int] = [:]
    /// Conversations whose read the disk refused: marked again while they show.
    var readOwed: Set<ID16> = []
    /// What the extensions' last snapshot was made from; nil writes the next one whatever it holds.
    var snapshotInputs: SnapshotInputs?
    /// The queue batch being processed; the next waits for it.
    var processGate: Task<Void, Never>?
    /// What waits in the store is gone through behind a connect's first read (`resumeWaitingChats`).
    var waitingPass: Task<Void, Never>?
    var isWaitingPassConnected = false
    /// A connect came while the pass of an earlier one ran: one more follows.
    var isWaitingPassDue = false
    /// Full rooms that were gone through since the queue was last asked for (`goThrough`), and how
    /// often in a row one got no answer.
    var roomsGoneThrough = Set<MessagesEngine.FullRoom>()
    var roomTries = [MessagesEngine.FullRoom: Int]()
    /// Waiting for the end of a queue batch: (conversation, sender) to client ids.
    var pendingDelivered: [ID16: [ID16: [ID16]]] = [:]
    /// For messages that landed in the conversation on screen, flushed with the delivered ones.
    var pendingRead: [ID16: [ID16: [MessagesEngine.ReadTarget]]] = [:]
    /// Read positions stored and not yet told: the batch tells them once it is shown. Lost, the
    /// next connect tells them (`resendReadPositions`).
    var readPositionsDue: Set<ID16> = []
    /// The requests that follow batches, beside their line (`tellServer`): one round at a time, and
    /// one more when asked meanwhile.
    var telling: Task<Void, Never>?
    var tellAsked = false
    /// The server's waits that run, each with its end (`serverWaitRuns`).
    var serverWaits: [ServerWait: UInt64] = [:]
    /// The server's wait holds the sends, also while one of them asks again: until one ends otherwise.
    var serverHoldsSends = false
    /// The messages shown as "Waiting to send" for it (`outbox` rows), each with its chat.
    var longHeld: [Int64: String] = [:]
    /// The same for messages whose photo or file waits to go up (`showHeldUploads`), by client id.
    var heldUploads: Set<String> = []
    var tellsBatch = false
    /// The active loop's drain and a background send's never interleave.
    var draining = false
    var drainAgain = false
    /// A send's answer could not be stored: the outbox rests for `messagesWriteRetryDelay`, for
    /// every caller, so one item is never posted again and again while writes fail.
    var outboxResting = false
    /// For a countdown action held by a failed store write.
    var countdownHoldRetryTask: Task<Void, Never>?
    var countdownHoldRetryAttempts = 0
    var countdownHoldRetryRun = 0
    /// True until the held countdown action leaves `.queued` or the session retires. Keeps the
    /// retry when dispatch is not possible for a moment (`active`, `outboxResting`,
    /// `skipCountdownActions`, a gate).
    var countdownHoldRetryOwed = false
    /// What the server last confirmed; nil until it does, so a failed upload is tried again on the
    /// next connect.
    var pushSentKey: String?

    // Photos, videos and files (`MessagesEngine+Media`).
    /// Uploads by message row; downloads by attachment row.
    var uploadTasks: [Int64: UploadTask] = [:]
    /// By the prepared file's name, which no other item ever has.
    var openReserves: [String: OpenReserve] = [:]
    /// The server ids of the kept sealed files whose hash this launch has seen to be right.
    var checkedSending: Set<String> = []
    var places = UploadPlaces()
    /// `again`: asked for while it ran, which may have read the rows before.
    var grantingPlaces: (isRunning: Bool, again: Bool) = (false, false)
    /// Open uploads in parts by row, and when the server first did not know one, by its server id.
    var uploadReach: [Int64: UploadReach] = [:]
    var unknownUploads: [String: UInt64] = [:]
    /// `again`: asked for while it ran, which may have read the list before.
    var endingUploads: (isRunning: Bool, again: Bool) = (false, false)
    var loadTasks: [Int64: (id: UUID, task: Task<Void, Never>)] = [:]
    /// Profile and group pictures on their way up.
    var pictureUploads: [UUID: (since: ContinuousClock.Instant, task: Task<HTTPURLResponse, any Error>)] = [:]
    /// Card, profile and group pictures on their way down, until they are opened.
    var pictureDownloads: [UUID: (serverID: String, task: Task<Data, any Error>)] = [:]
    // Of an object on its way down (`MessagesEngine+Incoming`), by the attachment's server id.
    var downloadAddresses: [String: DownloadAddress] = [:]
    /// The furthest its file ever got.
    var downloadReach: [String: (row: Int64, bytes: Int)] = [:]
    /// Fetched from zero again, after one made of parts was not the object.
    var incomingAgain: Set<String> = []
    /// Its file where no part may be kept.
    var unkeptDownloads: [String: URL] = [:]
    /// Messages whose card picture is being fetched now, so a resume never fetches one twice.
    var cardImageLoads: Set<Int64> = []
    /// Card pictures waiting for another try after a passing failure, by message row. The one owner
    /// of their retries (`scheduleCardImageRetry`).
    var cardImageRetries: [Int64: CardImageRetry] = [:]
    var cardImageConnectTryAt: UInt64 = 0
    /// Attachment rows waiting for a download slot, in order (S12.3: at most 3 at once).
    var loadQueue: [Int64] = []
    /// Asking for photos whose message came first (`askForAwaitedPhotos`).
    var awaitedQuestions: Task<Void, Never>?
    /// What this device takes, told to the account's others (`tellOwnDevices`): still to be said, and on
    /// its way.
    var isWordOwed = false
    var ownWord: Task<Void, Never>?
    /// Large videos that load only because their chat is open: they stop when it is left
    /// (`syncOpenChatLoads`).
    var openChatLoads: [Int64: ID16] = [:]
    /// Of those, and of photos whose object got a new name, the ones told to stop whose task has not ended
    /// yet: none starts again before.
    var stoppingLoads: Set<Int64> = []
    /// Of those, the ones asked for meanwhile: they start again once their task has ended.
    var askedLoads: Set<Int64> = []
    /// The large videos of the open chats that wait for a try of their own, with their chat and object.
    var openChatWaits: [Int64: OpenChatWait] = [:]
    /// Messages whose upload iOS cut short: they wait for Plain's return (`retryLater`).
    var cutUploads: Set<Int64> = []
    /// The next retry's wake, when one is set.
    var transferWake: Task<Void, Never>?
    var transferWakeAt: UInt64 = .max
    /// By message, so progress is sent only when it moves.
    var transferShown: [String: Double] = [:]
    /// What is on its way here, by its object.
    var loadsShown: [String: LoadShown] = [:]
    /// The downloads whose progress still counts: none once its end is known.
    var tellingLoads: Set<UUID> = []
    /// When a download that is just ending tries again, by row.
    var nextTries: [Int64: UInt64] = [:]
    /// Sends staging or committing their rows, by message client id.
    let pendingAdmissions = PendingAdmissions()
    /// Edits, unsends and reactions on their way into the outbox (`sendsGoing`).
    var actsBeingStored = 0
    /// Made when first needed, removed on retire.
    var stagingFolder: URL?
    /// The rows of the last run are marked in this session's store.
    var transfersRecovered = false
    /// The rows of a run that died are being marked: nothing starts from them yet.
    var recoveringTransfers = false

    // Share profile.
    var liveCodes: [(n: String, issued: ContinuousClock.Instant)] = []
    /// Meet codes for this phone's published People Nearby ids: recognized, never consumed (several
    /// people nearby may add the same phone).
    var nearbyCodes: [(n: String, issued: ContinuousClock.Instant)] = []

    var profilePhoto: Data?
    var profilePhotoLoaded = false
    var profileSyncing = false
    /// Tests wait for these to end (`closeForTest`).
    var accountDataSyncs = 0
    /// As `accountDataSyncs`.
    var connectWorks = 0
    /// A read asked for while one was running: it runs again after.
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
    var photoFetches: Set<ID16> = []
    /// Groups whose photo this device is sending again now (`repeatGroupPhoto`).
    var groupPhotoRepeats: Set<String> = []
    /// This device's changes to a group's photo or name being waited on (`groupChangeLanded`), and
    /// the ones the server refused.
    var groupChangesWaiting: Set<ID16> = []
    var groupChangesRefused: Set<ID16> = []
    /// Attachments this device uploaded for a group's photo, with the picture each holds. Only
    /// these are taken from this device's own file when their change comes back; another member's
    /// ref is downloaded and opened, so one that does not hold the picture is never kept.
    var groupPhotoUploads: [ID16: Bytes32] = [:]
    /// `publishAll`'s pump: the newest call's number, the newest call a finished round covered, the
    /// task running rounds, and the waiting calls.
    var publishRequested: UInt64 = 0
    var publishCovered: UInt64 = 0
    var publishPump: Task<Void, Never>?
    var publishWaiters: [(target: UInt64, done: CheckedContinuation<Void, Never>)] = []
    /// The photos last published to the interface, by account id.
    var photosPublished: [String: ProfilePhotoFile]?
    /// When the last pass over expiring and owed photos ran.
    var photoCheckAt: UInt64?

    /// A background wake reads the queue (`collectAway`).
    var collectsAway = false
    var collecting: Task<Void, Never>?
    /// The wake ended at its limit with Plain in front: `collecting` ends as Plain's own read does.
    var collectsInFront = false
    /// From a wake's start until Plain is opened: nothing is up- or downloaded for messages. The
    /// rows wait in the store, and a wake's seconds go to the texts.
    var picturesWait = false

    // Account data (docs/messages-account-data.md): the keys, the settings record as last applied,
    // and the loops that keep the settings and the history log in step.
    var dataKeys: AccountData.Keys?
    /// Kept so applying messages does not ask the Keychain each time. Dropped on key change, join,
    /// replace, sign-out, account switch and reset.
    var cachedAccountKey: (account: ID16, key: AccountKey)?
    /// Kept so opening envelopes does not ask the Keychain each time. Dropped on prekey deletion,
    /// rotation, sign-out, account switch and reset.
    var prekeyCache: [ID16: PrekeyPrivate] = [:]
    var lastSettings: [String: Any]?
    /// The store's reaction-uses revision of the quick rows last published.
    var quickReactionsRevision: UInt64 = 0
    var lastGalleryPinMs: UInt64 = 0
    var settingsSyncing = false
    var settingsAgain = false
    /// Passes started, and the calls waiting for a pass that began after them (`syncSettings`).
    var settingsPasses: UInt64 = 0
    var settingsWaiters: [(pass: UInt64, done: CheckedContinuation<Bool, Never>)] = []
    /// What `settings.answered` holds once this sign-in's settings were answered: a later sign-in on
    /// the same store has another token.
    var signInMark: Data { Data((stored?.tokenID ?? "").utf8) }
    /// Right before the last request of the pass under way.
    var settingsTryStart: ServerReach.Mark?
    /// The pass owed after one the link or the server failed (`oweSettings`). `isNetwork`: it heard
    /// nothing, so a sign that the server is back brings it forward. `isFirst`: after a wait of
    /// `messagesFirstSettingsRetryBackoff`.
    var settingsRetry: (at: UInt64, isNetwork: Bool, isFirst: Bool, task: Task<Void, Never>)?
    /// Owed passes begun since the last that got through; `first` after the short waits.
    var settingsRetries = (first: 0, usual: 0)
    /// The time a pass was last brought forward to.
    var settingsBroughtForward: UInt64?
    func stopSettingsRetry() {
        settingsRetry?.task.cancel()
        settingsRetry = nil
    }
    /// A reapply of the last record asked for, and the calls waiting for it.
    var settingsReapply = false
    var reapplyWaiters: [CheckedContinuation<Void, Never>] = []
    var historyFlushing = false
    var historyFlushAgain = false
    var historyFlushForceAgain = false
    var historyFlushSessionLeftoversAgain = false
    /// Passes started, and the calls waiting for one to end (`flushHistory`).
    var historyFlushPasses: UInt64 = 0
    var historyFlushWaiters: [(pass: UInt64, done: CheckedContinuation<Void, Never>)] = []
    var historyReading = false
    var historyReadAgain = false
    /// Passes started, and the calls waiting for one to end (`readHistory`).
    var historyReadPasses: UInt64 = 0
    var historyReadWaiters: [(pass: UInt64, done: CheckedContinuation<Bool, Never>)] = []
    /// Failed history writes in a row.
    var historyRetry = HistoryRetry()
    /// History reads the server refused as too many.
    var historyReadLimit = HistoryReadLimit()
    /// When the scheduled flush runs, and what waits for it; batches meanwhile join it.
    var historyFlushDue: ContinuousClock.Instant?
    var historyFlushTask: Task<Void, Never>?
    var historyFlushScheduled: Bool { historyFlushDue != nil }
    /// The server refused a forget as too many: no scheduled flush asks before this, unless
    /// `historyForgetAsked` (a new deletion, a queue batch, a connect).
    var historyForgetPausedUntil: ContinuousClock.Instant?
    var historyForgetAsked = false
    /// A history upload waits for a text: the outbox asks for it when it has none left to send.
    var historyHeld = false
    /// When texts began to hold it back; nil once an upload went.
    var historyHeldSince: ContinuousClock.Instant?
    /// No upload before this: what was cut off still leaves the phone, the server asked for it, or
    /// small batches keep their distance.
    var historyPausedUntil: ContinuousClock.Instant?
    /// The outbox loop was asked to look and has not begun.
    var outboxWoken = false
    /// Something other than a receipt is being sent.
    var isSending = false
    /// Senders whose device lists one history pass already fetched again.
    var historyRefreshed: Set<ID16> = []

    // Sign-in and enrollment in progress.
    /// A second resume waits for it instead of starting another.
    var enrollTask: Task<Void, any Error>?
    var setupStep: MessagesSetupStep = .publishing
    /// The account key the server's list is signed by and this phone lacks: what `keyWatch` looks
    /// for.
    var keyWanted: (account: ID16, key: Bytes32)?
    /// Looks for `keyWanted` while the ask is on screen, so a key that iCloud Keychain brings late
    /// finishes setup by itself.
    var keyWatch: Task<Void, Never>?
    /// The next try of a setup the network stopped.
    var enrollRetry: Task<Void, Never>?
    /// Use Another Device (MessagesEngine+Join.swift).
    var joins = JoinEngineState()
    /// Delete Account is running on this phone.
    var deletingAccount = false
    /// Counts block changes: a block list read meanwhile is read again (`syncBlocks`).
    var blockChanges = 0
    /// A list read during a Block or Unblock call may be older than its change.
    var blocksInFlight = 0
    /// Blocks of Plain Team under way on this phone: a body to it the server answers meanwhile may
    /// have been dropped by the block, so it is settled as refused (`settle`).
    var teamBlocksInFlight = 0
    /// One sync at a time: an older list applied after a newer sync saved the restore mark would
    /// delete a block that went back up. One asked for meanwhile runs when it ends.
    var blocksSync: Task<Bool, Never>?
    var blocksSyncAgain = false
    /// The last write of `blocksSyncOwed` to the session file held.
    var blocksOwedSaved = true
    var blocksRetry: Task<Void, Never>?
    /// One at a time: a second would take the first's new keys for orphans.
    var prekeyUpkeep = false
    /// Read from the store once (`loadKeeping`); nil with `keepingLoaded` is a device that was told
    /// nothing.
    var longKeeping: LongKeeping?
    var queueReadToEnd: QueueReadToEnd?
    var keepingLoaded = false
    /// A far-key round is under way.
    var keepsPrekeysLong = false
    /// The server refused far keys: none are sent before this time of its clock.
    var prekeysRestUntil: UInt64?
    /// The last share-profile check, held until its `add`.
    var staged: [String: MessagesEngine.StagedCheck] = [:]
    /// A second tap does not act twice.
    var addsUnderWay: Set<String> = []
    /// Conversations whose `request_accepted` row landed while `createDM` asked the server about
    /// them: the accept wins over the "Requested" mark that the answer would set.
    var acceptsWhileCreating: Set<ID16> = []
    /// DMs whose `request_accepted` came while one of their items was being sent: a
    /// `request_pending` that item gets was given before the accept, so it goes again at once.
    var acceptsWhileSending: Set<ID16> = []
    /// `request_accepted` rows per DM this run. A reserve refused `request_pending` compares the
    /// count from before it asked: an accept that came meanwhile is newer than the refusal, so the
    /// upload asks again instead of waiting.
    var acceptCounts: [ID16: Int] = [:]
    /// One `recheckRequests` at a time. A connect meanwhile sets `requestRecheckAgain`, and one
    /// more pass follows.
    var requestRecheckRunning = false
    var requestRecheckAgain = false
    /// Where the next recheck's window of waiting DMs starts (newest first), so a request older
    /// than the window is reached in turn.
    var requestRecheckOffset = 0
    /// One pass of `sendOwedAccepts` at a time.
    var owedAcceptsRunning = false
    /// Accounts whose earlier device lists this run fetched to check an old commit (`chain(of:)`),
    /// and the fetches a second caller waits for.
    var listHistoryDone: Set<ID16> = []
    var listHistoryFetches: [ID16: Task<Bool, Never>] = [:]
    /// When a fetch last did not answer (`nowMs`).
    var listHistoryFailed: [ID16: UInt64] = [:]

    /// The queue started again below this phone's place (`resetQueueCursor`): how often, so a page
    /// asked for before is not taken after, and whether the store still has to take it.
    var queueResets = 0
    var queueResetOwed = false
    /// The queue was read from its start for a refused acknowledgement, and none was taken since.
    var hasReadAgain = false
    /// Queue reads that ask in front, and the pages of reads begun in the background, from the
    /// request until they are applied (`startReadingInFront`).
    var queueReadsInFront = 0
    var queueAsksBehind: [UUID: QueuePageAsk] = [:]
    /// Pages asked for while the one before is stored, each with whether its answer says that the
    /// queue began again.
    var queueAsksEarly: [UUID: Bool] = [:]
    /// The queue is known to have begun again, and a page of its old numbers is still being applied:
    /// nothing is acknowledged until `resetQueueCursor`.
    var acksStopped = false
    func stopAcks() {
        acksStopped = true
        telling?.cancel()
        telling = nil
    }
    let queuePage = PageSize(whole: FixedChoices.messagesQueuePage)
    let historyPage = PageSize(whole: FixedChoices.messagesHistoryPage)
    var historyPageAsked: ContinuousClock.Instant?
    var historyUpload = PageSize(whole: FixedChoices.messagesHistoryUpload, quick: FixedChoices.messagesUploadQuick)
    var historySingles = HistorySingles()

    /// What this device last told each conversation about its own typing.
    var typingOut: [ID16: TypingOut] = [:]
    /// Streams this session opened (`forgetSlowTyping`).
    var typingStreams = 0
    /// Who is typing in each conversation, by account.
    var typingIn: [ID16: [ID16: TypingIn]] = [:]
    /// By device and conversation: an older or repeated signal is dropped (typing has no replay
    /// record).
    var typingSeen: [TypingSource: UInt64] = [:]
    var typingExpiry: Task<Void, Never>?
    /// A cancelled expiry task never clears its successor.
    var typingExpiryRun = 0
    /// When a sender's device list was last read for a typing signal from a device not known.
    var typingListReads: [ID16: UInt64] = [:]
    /// Senders whose message landed in the batch being processed: their bubbles leave when the
    /// batch is published, with the message.
    var typingEndedInBatch: [(conversation: ID16, account: ID16)] = []

    // Comment mentions (`MessagesEngine+CommentMentions`).
    /// By comment id: a reconcile never asks about one.
    var commentPostsInFlight: [String: Int] = [:]
    /// By comment id: a settle never repeats one.
    var commentDeletesInFlight: Set<String> = []
    /// The one Delete of each comment under way: another tap of Delete joins it, and the upkeep
    /// leaves it alone, so two requests never settle one row against each other.
    var commentDeleteTasks: [String: (run: Int, task: Task<CommentDeleteOutcome, Never>)] = [:]
    var commentDeleteRun = 0
    /// The latest publication of the pending Deletes: an older read, or one begun before a Sign
    /// Out, is never emitted.
    var commentsDeletingGeneration = 0
    /// The pending Deletes last published, with the store they were read from.
    var commentsDeletingKnown: (store: MessagesStore, ids: Set<UUID>)?
    /// The last read of the pending Deletes failed: the upkeep reads and publishes them again.
    var commentsDeletingStale = false
    var commentUpkeepTask: Task<Void, Never>?
    /// A cancelled upkeep never clears its successor.
    var commentUpkeepRun = 0
    /// The upkeep was asked for while one was armed: it looks again once that step is done.
    var commentUpkeepRecheck = false
    /// A late card's take-back that the store could not record as owed: the upkeep stays armed for
    /// it.
    var commentLateTakeBackOwed = false
    /// By comment key, with whether another was asked meanwhile (it runs after, never beside).
    var commentTakeBacksRunning: [String: Bool] = [:]
    /// Late scans that wait for the running pass of a comment and the one after it.
    var commentTakeBackWaiters: [String: [CheckedContinuation<Bool, Never>]] = [:]
    /// A late-card scan is running, and whether another was asked meanwhile.
    var commentLateScanRunning = false
    var commentLateScanAgain = false
    /// Queue batches that wait for a scan begun after they asked.
    var commentLateScanWaiters: [CheckedContinuation<Void, Never>] = []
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

    /// Cancels its tasks, resumes every waiter once, revokes its store lease, closes provisional
    /// stores and clears credentials. Does not close `store.base`.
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
        pathTask?.cancel()
        pathTask = nil
        telling?.cancel()
        telling = nil
        stopSettingsRetry()
        countdownHoldRetryRun &+= 1
        countdownHoldRetryTask?.cancel()
        countdownHoldRetryTask = nil
        countdownHoldRetryAttempts = 0
        countdownHoldRetryOwed = false
        visibleTask?.cancel()
        visibleTask = nil
        friendTimer?.cancel()
        friendTimer = nil
        for account in copyRests.keys {
            copyRests[account]?.end?.cancel()
            copyRests[account]?.end = nil
        }
        asking?.cancel()
        asking = nil
        collecting?.cancel()
        waitingPass?.cancel()
        waitingPass = nil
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
        awaitedQuestions?.cancel()
        awaitedQuestions = nil
        ownWord?.cancel()
        typingExpiry?.cancel()
        typingExpiry = nil
        for running in uploadTasks.values { running.task.cancel() }
        uploadTasks = [:]
        openReserves = [:]
        places = UploadPlaces()
        for upload in pictureUploads.values { upload.task.cancel() }
        pictureUploads = [:]
        for download in pictureDownloads.values { download.task.cancel() }
        pictureDownloads = [:]
        for entry in loadTasks.values { entry.task.cancel() }
        loadTasks = [:]
        openChatLoads = [:]
        stoppingLoads = []
        askedLoads = []
        openChatWaits = [:]
        cutUploads = []
        for entry in cardImageRetries.values { entry.task?.cancel() }
        cardImageRetries = [:]
        pendingAdmissions.retireAll()
        transferShown = [:]
        loadsShown = [:]
        tellingLoads = []
        nextTries = [:]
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

/// For one picture (its server id: an edit's new picture starts over). A 429's Retry-After holds
/// even across a connect.
struct CardImageRetry {
    var serverID: String
    var attempts: Int
    var notBeforeMs: UInt64
    var task: Task<Void, Never>?
}

