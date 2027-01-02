import BrowserCore
import Foundation
import MessagesCore
import PerfSignposts
import PlainSQLite
import SQLite3
import Synchronization
import os

/// Every outside thing is a seam, so tests script them.
struct MessagesEngineConfiguration: Sendable {
    var server: FixedChoices.MessagesServer
    /// Plain Team's account on this server (`FixedChoices.plainTeam`). Nil: no account is Plain
    /// Team.
    var plainTeam: ID16?
    /// Plain Team's account key as the app ships it (the trust anchor): its marks and answers are
    /// kept, and anything is sealed to it, only while its pinned key is this one.
    var plainTeamKey: Data?
    /// Tests point the engine at a local server; nil is the server's own host.
    var baseURL: URL?
    /// `Application Support/<storeName>`; nil keeps everything in memory (tests).
    var directory: URL?
    /// `Plain-Client`: `ios/<CFBundleVersion>/<protocol version>`.
    var clientHeader: String
    var secrets: any SecretStore
    var transport: any MessagesTransport
    /// The App Group's files the extensions read, and the Darwin notification posted after each
    /// snapshot write. Nil: no extensions (tests).
    var shared: MessagesSharedFiles?
    var trustNotification: String?
    /// The dev server's sign-in secret, in Debug builds and tests only.
    var devAuthSecret: String?
    /// Unix milliseconds.
    var now: @Sendable () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) }
    /// Waits; tests make it instant.
    var sleep: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    /// Waits of `scheduleRevocationRetry`; nil falls back to `sleep`.
    var revocationSleep: (@Sendable (TimeInterval) async -> Void)? = nil
    /// In 0..<1, for jitter.
    var random: @Sendable () -> Double = { Double.random(in: 0..<1) }
    /// How long setup waits for the account key from iCloud Keychain, and how often it looks.
    var accountKeyWait: TimeInterval = FixedChoices.messagesAccountKeyWait
    var accountKeyPoll: TimeInterval = FixedChoices.messagesAccountKeyPoll
    /// How long setup rests after the server could not be reached; nil never retries (tests that
    /// count requests).
    var enrollRetryDelay: TimeInterval? = FixedChoices.messagesEnrollRetryDelay
    /// How long accepted records wait before they go up to the history log.
    var historyUploadDelay: TimeInterval = FixedChoices.messagesHistoryUploadDelay
    /// How long history leaves a slow link alone after a cut-off upload.
    var historyCutPause: TimeInterval = FixedChoices.messagesHistoryCutPause
    /// How long history waits between small batches, once the single records of the hour are spent.
    var historyBatchPause: TimeInterval = FixedChoices.messagesHistoryBatchPause
    /// How long texts hold history back before one record goes.
    var historyHoldLimit: TimeInterval = FixedChoices.messagesHistoryHoldLimit
    /// How long a small queue page waits to show together with the next.
    var queuePageHold: Duration = FixedChoices.messagesQueuePageHold
    /// From one history page to the next on a slow link.
    var historyPageGap: TimeInterval = FixedChoices.messagesHistoryPageGap
    /// Pages one history pass reads at most; the next goes on from there.
    var historyPagesPerPass = 10_000
    /// A POST that took longer says that a whole history upload would hold up the texts.
    var slowPost: Duration = FixedChoices.messagesSlowPost
    var pictureUploadShare: Duration = FixedChoices.messagesPictureUploadShare
    /// Uploads one pass makes at most; the rest goes with the next. A backstop against a pass without an end.
    var historyUploadsPerPass = 1000
    /// Typing's own waits: real time, apart from `sleep`, whose test double jumps the clock.
    var typingWait: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    /// An element each time the network path comes back or changes. Nil: nothing is watched (tests).
    var networkReturns: (@Sendable () -> AsyncStream<Void>)? = nil
    /// Nil leaves no journal attached until `attachCountdownIntakeJournal(_:)` is called.
    var countdownJournalDirectory: URL? = nil
    /// Tests inject their own, so they never race with `ServerTime.shared`.
    var serverTime: ServerTime = .shared
    /// How long a background wake collects, and then waits for what is being stored.
    var awayCollectLimit: TimeInterval = FixedChoices.messagesAwayCollect
    var awayCollectSettle: TimeInterval = FixedChoices.messagesAwayCollectSettle
    /// For its best-effort flush before the erase.
    var signOutFlushWait: TimeInterval = FixedChoices.messagesSignOutFlushWait
    /// Shortens a long countdown message for its Live Activity, on this device. Nil: the card cuts
    /// the text at a word.
    var countdownLabelShortener: (any CountdownLabelShortening)? = nil
}

/// A signed prekey an enrollment sent, kept until the answer is known: when the answer was lost and
/// the server took it, these are the device's prekeys.
struct SavedPrekey: Codable, Sendable, Equatable {
    var pk: Data
    var sig: Data
}

/// What the device remembers about its session, beside the token (which is in the Keychain). A
/// small file, so the signed-out state costs no database (storage S4.4).
struct StoredSession: Codable, Sendable, Equatable {
    var accountID: String
    var handle: String?
    var memberNumber: Int
    var createdAtMs: UInt64
    var method: String
    /// Set once enrollment has been sent; its keys are in the Keychain by then.
    var deviceID: String?
    /// The enrollment's idempotency key, kept until the server's answer is known.
    var enrollmentKey: String?
    /// The version of the newest list sent with `deviceID` as its new device.
    var enrollmentListVersion: UInt64?
    /// Devices this phone was before `deviceID`, which the account's list may still hold. Every
    /// enrollment list leaves them out: the server refuses one in which the session's own device
    /// stays. Kept until the new device is in the store, or the list can hold them no more.
    var retiringDevices: [RetiringDevice]?
    var enrolled = false
    var banned = false
    var bannedRule: Int?
    var invalid = false
    var profileName = ""
    // The account's own profile (protocol §9A). Optional, so older session files still read.
    /// The server's revision this device's profile was last read from or written as.
    var profileRevision: UInt64?
    /// A name or photo this device holds that the server has not taken yet.
    var profilePending: ProfilePending?
    /// Nothing readable on the server and nothing here: ask for the name once.
    var profileAsk: Bool?
    /// When the server said (auth §7.6).
    var ended: MessagesSessionEnd?
    /// Of the enrollment request in flight (`enrollmentKey`).
    var enrollmentPrekeys: [SavedPrekey]?
    /// This phone asked the person what to do without the account key (`.keyMissing`). Kept across
    /// launches: the short wait before the ask never runs twice for one sign-in.
    var keyAsked: Bool?
    /// The list the device that let this one in had accepted (Use Another Device): a head signed by
    /// the key it brought (`joinCheckpointKey`) must be it or chain from it before this phone
    /// enrolls under it, however the key came (protocol §6A step 4). A check that fails never drops
    /// it, and only a newer scan replaces it.
    var joinCheckpointVersion: UInt64?
    var joinCheckpointHash: String?
    var joinCheckpointKey: String?
    /// Public key (hex) of a scan-joined key whose session met a `session_invalid` or revoked
    /// stream: never reused for the account until a newer scan saves a fresh checkpoint for it.
    var joinRevoked: String?
    /// The id of the session's token (`PendingSignOuts.id`). The file and the Keychain item are
    /// written apart, and either can fail, so this file names the account of that token only: one
    /// with no id, or from another session, names no token's owner.
    var tokenID: String?

    /// The next device id is a new one. One made and never sent is in no list and is not kept.
    mutating func retireDevice() {
        if let deviceID, enrollmentKey == nil || enrollmentPrekeys != nil {
            // Sent by a build that kept no version: only success drops it.
            let version = enrollmentListVersion ?? (enrollmentKey == nil ? 0 : .max)
            var retiring = (retiringDevices ?? []) + [RetiringDevice(id: deviceID, listVersion: version)]
            // The first is the one the list held when this began.
            if retiring.count > FixedChoices.messagesRetiringDevices { retiring.remove(at: 1) }
            retiringDevices = retiring
        }
        deviceID = nil
        enrollmentKey = nil
        enrollmentPrekeys = nil
        enrollmentListVersion = nil
    }

    /// Lists only go up by one, so one that reached a device's version without it never takes it.
    mutating func dropRetired(listVersion: UInt64, listHolds: (String) -> Bool) {
        retiringDevices?.removeAll { $0.listVersion <= listVersion && !listHolds($0.id) }
        if retiringDevices?.isEmpty == true { retiringDevices = nil }
    }

    /// When the session that scanned ended: a key a scan brought has nothing left to serve, and
    /// without its checkpoint no later session of the account takes it up again, whatever happened
    /// to the note that deletes it.
    mutating func dropJoinCheckpoint() {
        joinCheckpointVersion = nil
        joinCheckpointHash = nil
        joinCheckpointKey = nil
    }

    /// `MessagesEngine.blocksSyncOwed`.
    var blocksSyncOwed: Bool?
    /// The server ended this device's session, and deleted its queue. Until the device is bound
    /// again (`noteEndedQueue`).
    var queueEnded: Bool?
    /// A new name or photo the conversations are still owed because a write failed
    /// (`MessagesEngine.resumeProfileAnnounce`).
    var profileAnnounceOwed: ProfileAnnounceOwed?
}

struct RetiringDevice: Codable, Sendable, Equatable {
    var id: String
    /// The newest list it was sent for; 0 for one the list already had.
    var listVersion: UInt64
}

/// Of the account's name and photo (`announceProfile`).
struct ProfileAnnounceOwed: Codable, Sendable, Equatable {
    /// `no_avatar` goes even where this device never sent a photo.
    var removed: Bool
    /// Every conversation is marked as owing the profile: marking them again would send it twice.
    var marked: Bool
}

/// Why a profile waits for the server (protocol §9A "Writing").
enum ProfilePending: String, Codable, Sendable {
    /// Written on top of whatever the server has (last writer wins).
    case saved
    /// Kept without a save (Apple's name for a new account): it never replaces a profile the server
    /// has.
    case kept
}

/// The store, the network client and the sync loops behind `MessagesService`. One actor: every
/// change to the engine's state is serialized here, the database work runs on the SQLite layer's
/// queues and the network on URLSession's.
actor MessagesEngine: MessagesBackend {
    /// Closed before a signed-out account's files go, open while an account is ready.
    nonisolated let teamLogGate: TeamLogGate? = TeamLogGate(open: false)
    static let log = Logger(subsystem: "dev.abrahamgonzalez.plainbrowser", category: "messages")

    private final class DroppedHistoryRowLogBox: Sendable {
        let hook = Mutex<(@Sendable (String) -> Void)?>(nil)
    }

    private static let droppedHistoryRowLogBox = DroppedHistoryRowLogBox()

    /// Test seam: the line logged by `logDroppedHistoryOutRow`.
    nonisolated static var droppedHistoryRowLog: (@Sendable (String) -> Void)? {
        get { droppedHistoryRowLogBox.hook.withLock { $0 } }
        set { droppedHistoryRowLogBox.hook.withLock { $0 = newValue } }
    }

    private final class UnsendableLeftoversLogBox: Sendable {
        let hook = Mutex<(@Sendable (String) -> Void)?>(nil)
    }

    private static let unsendableLeftoversLogBox = UnsendableLeftoversLogBox()

    /// Test seam: the line logged by `logUnsendableLeftovers`.
    nonisolated static var unsendableLeftoversLog: (@Sendable (String) -> Void)? {
        get { unsendableLeftoversLogBox.hook.withLock { $0 } }
        set { unsendableLeftoversLogBox.hook.withLock { $0 = newValue } }
    }

    private final class DroppedForeignLeftoversLogBox: Sendable {
        let hook = Mutex<(@Sendable (String) -> Void)?>(nil)
    }

    private static let droppedForeignLeftoversLogBox = DroppedForeignLeftoversLogBox()

    /// Test seam: the line logged by `logDroppedForeignLeftovers`.
    nonisolated static var droppedForeignLeftoversLog: (@Sendable (String) -> Void)? {
        get { droppedForeignLeftoversLogBox.hook.withLock { $0 } }
        set { droppedForeignLeftoversLogBox.hook.withLock { $0 = newValue } }
    }

    private final class UnprovenOwnerLeftoversLogBox: Sendable {
        let hook = Mutex<(@Sendable (String) -> Void)?>(nil)
    }

    private static let unprovenOwnerLeftoversLogBox = UnprovenOwnerLeftoversLogBox()

    /// Test seam: the line logged by `logUnprovenOwnerLeftovers`.
    nonisolated static var unprovenOwnerLeftoversLog: (@Sendable (String) -> Void)? {
        get { unprovenOwnerLeftoversLogBox.hook.withLock { $0 } }
        set { unprovenOwnerLeftoversLogBox.hook.withLock { $0 = newValue } }
    }

    private final class SwitchSkippedLeftoversLogBox: Sendable {
        let hook = Mutex<(@Sendable (String) -> Void)?>(nil)
    }

    private static let switchSkippedLeftoversLogBox = SwitchSkippedLeftoversLogBox()

    /// Test seam: the line logged by `logSwitchSkippedLeftoversCapture`.
    nonisolated static var switchSkippedLeftoversLog: (@Sendable (String) -> Void)? {
        get { switchSkippedLeftoversLogBox.hook.withLock { $0 } }
        set { switchSkippedLeftoversLogBox.hook.withLock { $0 = newValue } }
    }

    private final class LedgerRecoveryLogBox: Sendable {
        let hook = Mutex<(@Sendable (String) -> Void)?>(nil)
    }

    private static let ledgerRecoveryLogBox = LedgerRecoveryLogBox()

    /// Test seam: the line logged by `logLedgerRecovery(file:step:outcome:)`.
    nonisolated static var ledgerRecoveryLog: (@Sendable (String) -> Void)? {
        get { ledgerRecoveryLogBox.hook.withLock { $0 } }
        set { ledgerRecoveryLogBox.hook.withLock { $0 = newValue } }
    }

    #if DEBUG
    /// Tests (`setAfterSettingsWrittenForTests`, `setKnownSettingsReadForTests`).
    var afterSettingsWrittenForTests: (@Sendable () async -> Void)?
    var knownSettingsReadForTests: (@Sendable () async -> Void)?

    private final class HistoryRecordSealerOverrideBox: Sendable {
        let hook = Mutex<(@Sendable (HistoryRecord) throws -> (id: Data, blob: Data))?>(nil)
    }

    private static let historyRecordSealerOverrideBox = HistoryRecordSealerOverrideBox()

    /// Test seam: replaces `keys.sealRecord(_:)` inside `accountDataLeftovers()` (DEBUG builds
    /// only).
    nonisolated static var historyRecordSealerOverride: (@Sendable (HistoryRecord) throws -> (id: Data, blob: Data))? {
        get { historyRecordSealerOverrideBox.hook.withLock { $0 } }
        set { historyRecordSealerOverrideBox.hook.withLock { $0 = newValue } }
    }
    #endif

    /// A `history_out` row that can never be sent, dropped during Sign Out. Logs only the hex
    /// record id and the reason, never row content.
    nonisolated static func logDroppedHistoryOutRow(recordID: Data, reason: String) {
        let recordIDHex = Hex.encode(recordID)
        let line = "messages.signOut dropped unsendable history_out row id=\(recordIDHex) reason=\(reason)"
        log.error("messages.signOut dropped unsendable history_out row id=\(recordIDHex, privacy: .public) reason=\(reason, privacy: .public)")
        droppedHistoryRowLog?(line)
    }

    /// `accountDataLeftovers(strict: true)` goes on without unsent history rows because the account
    /// key cannot arrive. Logs only the row count and the reason.
    nonisolated static func logUnsendableLeftovers(rows: Int?, reason: String) {
        let countText = rows.map(String.init) ?? "unknown"
        let line = "messages.leftovers unsendable rows=\(countText) reason=\(reason)"
        log.error("messages.leftovers unsendable rows=\(countText, privacy: .public) reason=\(reason, privacy: .public)")
        unsendableLeftoversLog?(line)
    }

    /// A leftovers file belonging to another account is dropped. No account ids in the log.
    nonisolated static func logDroppedForeignLeftovers() {
        let line = "messages.leftovers dropped foreign file"
        log.error("messages.leftovers dropped foreign file")
        droppedForeignLeftoversLog?(line)
    }

    /// A leftovers file is kept unsent because the pending token's account cannot be proven. No
    /// account ids in the log.
    nonisolated static func logUnprovenOwnerLeftovers() {
        let line = "messages.leftovers unproven owner"
        log.error("messages.leftovers unproven owner")
        unprovenOwnerLeftoversLog?(line)
    }

    /// A confirmed account switch skips capturing leftovers because the Keychain `.session` token
    /// cannot be proven to match `session.json`. No ids in the log.
    nonisolated static func logSwitchSkippedLeftoversCapture(reason: String) {
        let line = "messages.leftovers switch skipped capture reason=\(reason)"
        log.error("messages.leftovers switch skipped capture reason=\(reason, privacy: .public)")
        switchSkippedLeftoversLog?(line)
    }

    /// Only the failure's kind and code are public: a database error's text can carry a row's
    /// content. A database error goes through `WriteFailures`, the one point for failed writes.
    nonisolated static func logFailure(_ site: StaticString, _ error: any Error) {
        if error is DatabaseError {
            WriteFailures.note(site, error)
            return
        }
        let kind: String
        switch error {
        case APIError.transport: kind = "no answer"
        case APIError.noLocalToken: kind = "no local token"
        case APIError.http(let status, let code, _, _):
            kind = "http \(status) \(publicCode(code))"
        case LedgerParseError.damaged: kind = "damaged"
        default:
            let e = error as NSError
            kind = "\(e.domain) \(e.code)"
        }
        log.error("\(site, privacy: .public) failed: \(kind, privacy: .public) \(String(describing: error), privacy: .private)")
    }

    /// The server's own short constant (`[a-z0-9_]`, at most 40 bytes), else "?": anything else the
    /// server sent may echo what was asked.
    nonisolated static func publicCode(_ code: String?) -> String {
        guard let code, !code.isEmpty, code.utf8.count <= 40,
              code.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) || $0 == "_" || ("0"..."9").contains($0) })
        else { return "?" }
        return code
    }

    let config: MessagesEngineConfiguration
    /// For what a sign-out left: its session, and that one's size, are gone by then.
    let leftoversUpload = PageSize(whole: FixedChoices.messagesHistoryUpload, quick: FixedChoices.messagesUploadQuick)
    let linkPace: LinkPace
    nonisolated let pagePace = PagePace()
    let partPace = PartPace()
    nonisolated let uploadPace: UploadPace
    let partTurn = PartTurn()
    let api: MessagesAPI
    /// The live session's, for answers, which come in outside the actor.
    nonisolated let liveReach: Mutex<ServerReach>
    nonisolated let apiBaseURL: URL
    nonisolated let engineID: UUID
    nonisolated let clientHeader: String
    nonisolated let countdownEffectsStore: CountdownAccountEffectsStore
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

    enum Replacement {
        case adoptSameAccount, adoptOtherAccount, erase, ended, startFresh
    }

    var current: AccountSession { didSet { liveReach.withLock { [reach = current.reach] in $0 = reach } } }
    private var generations: UInt64 = 0
    /// Extra bumps for countdown session-epoch changes (ban, unban) that do not call
    /// `replaceSession`.
    var countdownEpochBumps: UInt64 = 0
    var sessionEpoch: Int { Int(truncatingIfNeeded: current.key.generation &+ countdownEpochBumps) }
    var currentBatchEpoch: Int { sessionEpoch }
    @TaskLocal static var bound: SessionKey?
    /// Set only by the foreground Sign Out retry (`performPendingSignOutIntent`), so its flush and
    /// leftovers pass while `signOutQuarantined` is true.
    @TaskLocal static var signOutRetry = false
    /// The active wait window of `signOutRetry` inside `flushBeforeSignOut`: a flush task that
    /// outlives the deadline cannot start authenticated requests while quarantined.
    @TaskLocal static var signOutRetryFlushID: UUID?

    var allowsSignOutRetry: Bool {
        guard Self.signOutRetry else { return false }
        if let flushID = Self.signOutRetryFlushID {
            return activeSignOutRetryFlushes.contains(flushID)
        }
        return true
    }

    /// The one predicate for `MessagesAPI.refusesToken`.
    func refusesAuthenticatedRequest() -> Bool {
        signOutQuarantined && !allowsSignOutRetry
    }

    var scope: AccountSession? {
        guard let bound = Self.bound else { return current }
        return bound == current.key && current.live ? current : nil
    }

    var currentSessionKey: SessionKey { current.key }
    var hasLiveScope: Bool { scope != nil }

    /// Throws `.notSignedIn` when the session retired before `body` returned or is quarantined for
    /// a remembered Sign Out.
    func withSession<T>(_ body: () async throws -> T) async throws -> T {
        guard !refusesAuthenticatedRequest() else { throw MessagesError.notSignedIn }
        let key = Self.bound ?? current.key
        let value = try await Self.$bound.withValue(key) { try await body() }
        guard current.key == key, current.live, !refusesAuthenticatedRequest() else { throw MessagesError.notSignedIn }
        return value
    }

    /// As the throwing `withSession`, but returns `orElse`.
    func withSession<T>(orElse fallback: T, _ body: () async -> T) async -> T {
        guard !refusesAuthenticatedRequest() else { return fallback }
        let key = Self.bound ?? current.key
        let value = await Self.$bound.withValue(key) { await body() }
        guard current.key == key, current.live, !refusesAuthenticatedRequest() else { return fallback }
        return value
    }

    func withSession<T, E: Error>(orThrow retired: E, _ body: () async throws(E) -> T) async throws(E) -> T {
        guard !refusesAuthenticatedRequest() else { throw retired }
        let key = Self.bound ?? current.key
        let result: Result<T, E> = await Self.$bound.withValue(key) {
            do throws(E) { return .success(try await body()) } catch { return .failure(error) }
        }
        switch result {
        case .success(let value):
            guard current.key == key, current.live, !refusesAuthenticatedRequest() else { throw retired }
            return value
        case .failure(let error):
            throw error
        }
    }

    /// For an operation that replaces the session: accepts the successor key `body` returns.
    /// Refuses while quarantined unless inside `signOutRetry`.
    func withReplacingSession(_ body: () async throws -> SessionKey) async throws {
        guard !refusesAuthenticatedRequest() else { throw MessagesError.notSignedIn }
        let key = Self.bound ?? current.key
        let successor = try await Self.$bound.withValue(key) { try await body() }
        guard current.key == successor, current.live else { throw MessagesError.notSignedIn }
    }

    /// Runs `body` only when `key` is still the current live session. Escaping callbacks (progress
    /// handlers, timers, delegates) enter through this. Refuses while quarantined unless inside
    /// `signOutRetry`.
    func inSession(_ key: SessionKey?, _ body: @Sendable () async -> Void) async {
        guard let key, current.key == key, current.live, !refusesAuthenticatedRequest() else { return }
        await Self.$bound.withValue(key) { await body() }
    }

    /// Atomic, with no suspension: builds the successor, runs `carry`, retires the old session,
    /// installs the successor and emits what listeners see change.
    @discardableResult
    func replaceSession(_ reason: Replacement, carry: (AccountSession, AccountSession) -> Void = { _, _ in }) -> AccountSession {
        let old = current
        let shownTyping = Array(old.typingIn.keys)
        let oldJoinCode = old.joins.code
        let oldPendingJoins = old.joins.pending
        let oldJoinAvailability = old.joins.availability
        let oldSetupProblem = old.joins.problem
        let oldSetupStep = old.setupStep
        generations &+= 1
        let new = AccountSession(key: SessionKey(engine: engineID, generation: generations))
        carry(old, new)
        old.retire()
        endQueueReadWaits(of: old.key)
        current = new
        sessionFileUnreadable = false
        sessionItemUnreadable = false
        deviceKeyUnreadable = false
        storeOpenUnreadable = false
        pendingDeletesUnreadable = false
        pendingFolderEraseUnreadable = false
        localFilesUnreadable = false
        pendingSignOutsUnreadable = false
        Self.$bound.withValue(new.key) {
            emitSignOutQuarantined()
            for conversation in shownTyping { emit(.typing(conversationID: conversation.uuidString, people: [])) }
            if new.joins.code != oldJoinCode { emit(.joinCode(new.joins.code)) }
            if new.joins.pending != oldPendingJoins { emitPendingJoins() }
            if new.joins.availability != oldJoinAvailability { emit(.joinAvailability(new.joins.availability)) }
            if new.joins.problem != oldSetupProblem { emit(.setupProblem(new.joins.problem)) }
            if new.setupStep != oldSetupStep { emit(.setupStep(new.setupStep)) }
            setConnection(.offline)
        }
        return new
    }

    var session: StoredSession? {
        get { scope?.stored }
        set { scope?.stored = newValue }
        _modify {
            if let s = scope { yield &s.stored } else { var scratch: StoredSession? = nil; yield &scratch }
        }
    }
    var token: String? {
        get { scope?.token }
        set { scope?.token = newValue }
        _modify {
            if let s = scope { yield &s.token } else { var scratch: String? = nil; yield &scratch }
        }
    }
    var statusAsks: Int {
        get { scope?.statusAsks ?? 0 }
        set { scope?.statusAsks = newValue }
        _modify {
            if let s = scope { yield &s.statusAsks } else { var scratch = 0; yield &scratch }
        }
    }
    var statusApplied: Int {
        get { scope?.statusApplied ?? 0 }
        set { scope?.statusApplied = newValue }
        _modify {
            if let s = scope { yield &s.statusApplied } else { var scratch = 0; yield &scratch }
        }
    }
    var revocationSeq: UInt64 { scope?.revocationSeq ?? 0 }
    var revocationState: AccountSession.Revocation { scope?.revocation ?? .none }
    /// Tests: the session file's writes fail (a full disk).
    var sessionFileWriteFails = false
    func setSessionFileWriteFails(_ value: Bool) { sessionFileWriteFails = value }
    /// Tests: so many writes of it go through, then they fail.
    var sessionFileWritesLeft: Int?
    func setSessionFileWritesLeft(_ count: Int?) { sessionFileWritesLeft = count }
    /// Tests: fails the next `n` reads of `session.json`.
    var sessionFileReadFailuresRemaining = 0 // test seam
    func setSessionFileReadFailuresRemaining(_ count: Int) { sessionFileReadFailuresRemaining = count } // test seam
    /// Tests: removing `session.json` fails.
    var sessionFileRemoveFails = false
    func setSessionFileRemoveFails(_ value: Bool) { sessionFileRemoveFails = value }
    /// Of `StoreRecovery`, for this launch.
    var storeWasReset = false
    var storeWorkNotedNow: Set<StoreRecovery.Work> = []
    var storeNote: StoreRecovery.Note?
    #if DEBUG
    /// The reset ends after this step, as if the app had stopped there.
    var storeResetStopsAfter: Int?
    func setStoreResetStopsAfter(_ step: Int?) { storeResetStopsAfter = step }
    /// What a repair answers, without doing one.
    var storeRepairAnswer: StoreRecovery.RepairResult?
    func setStoreRepairAnswer(_ answer: StoreRecovery.RepairResult?) { storeRepairAnswer = answer }
    #endif
    /// Tests: removing store files fails.
    var storeFileRemoveFails = false
    func setStoreFileRemoveFails(_ value: Bool) { storeFileRemoveFails = value }
    /// Tests: fails the next `n` calls to `openStore`.
    var storeOpenFailuresRemaining = 0 // test seam
    func setStoreOpenFailuresRemaining(_ count: Int) { storeOpenFailuresRemaining = count } // test seam
    /// Tests: removing `profile-photo.jpg` fails.
    var profilePhotoRemoveFails = false
    func setProfilePhotoRemoveFails(_ value: Bool) { profilePhotoRemoveFails = value }
    #if DEBUG
    /// Tests: fails the next `n` reads of the `history.rescan-deletions` flag.
    var historyRescanFlagReadFailuresRemaining = 0 // test seam
    func setHistoryRescanFlagReadFailuresRemaining(_ count: Int) { historyRescanFlagReadFailuresRemaining = count } // test seam
    /// Tests: holds `.profile` events in `emit(_:)` until released.
    var profileEventsHeldForTest = false // test seam
    var heldProfileEventsForTest: [MessagesBackendEvent] = [] // test seam
    func setProfileEventsHeldForTest(_ held: Bool) { // test seam
        profileEventsHeldForTest = held
        if !held, !heldProfileEventsForTest.isEmpty {
            let events = heldProfileEventsForTest
            heldProfileEventsForTest = []
            let targets = listeners.withLock { $0.events }
            for event in events {
                for c in targets.values { c.yield(event) }
            }
        }
    } // test seam
    #endif
    /// Tests: `signouts.json` writes fail while reads still succeed.
    var pendingSignOutsWriteFails = false
    func setPendingSignOutsWriteFails(_ value: Bool) { pendingSignOutsWriteFails = value }
    /// Tests: writing `pending-folder-erase` fails.
    var pendingFolderEraseWriteFails = false
    func setPendingFolderEraseWriteFails(_ value: Bool) { pendingFolderEraseWriteFails = value }
    /// Tests: reading `pending-folder-erase` throws.
    var pendingFolderEraseReadFails = false
    func setPendingFolderEraseReadFails(_ value: Bool) { pendingFolderEraseReadFails = value }
    /// Tests: fails the next `n` reads of `pending-folder-erase`.
    var pendingFolderEraseReadFailuresRemaining = 0 // test seam
    func setPendingFolderEraseReadFailuresRemaining(_ count: Int) { pendingFolderEraseReadFailuresRemaining = count } // test seam
    /// Tests: fails the next `n` reads of `pending-deletes.json`.
    var pendingDeletesReadFailuresRemaining = 0 // test seam
    func setPendingDeletesReadFailuresRemaining(_ count: Int) { pendingDeletesReadFailuresRemaining = count } // test seam
    /// Tests: fails the next `n` reads of `profile-photo.jpg`.
    var profilePhotoReadFailuresRemaining = 0 // test seam
    func setProfilePhotoReadFailuresRemaining(_ count: Int) { profilePhotoReadFailuresRemaining = count } // test seam
    /// Tests: fails the next `n` reads of `forget-local-key`.
    var forgetLocalKeyReadFailuresRemaining = 0 // test seam
    func setForgetLocalKeyReadFailuresRemaining(_ count: Int) { forgetLocalKeyReadFailuresRemaining = count } // test seam
    /// Tests: fails the next `n` reads of `signout-<id>.json`.
    var leftoversReadFailuresRemaining = 0 // test seam
    func setLeftoversReadFailuresRemaining(_ count: Int) { leftoversReadFailuresRemaining = count } // test seam
    /// Tests: fails the next `n` writes of `signout-<id>.json`.
    var leftoversWriteFailuresRemaining = 0 // test seam
    func setLeftoversWriteFailuresRemaining(_ count: Int) { leftoversWriteFailuresRemaining = count } // test seam
    /// Tests: fails the next `n` modification-date reads in `sweepAttachmentFiles`.
    var fileModDateReadFailuresRemaining = 0 // test seam
    func setFileModDateReadFailuresRemaining(_ count: Int) { fileModDateReadFailuresRemaining = count } // test seam
    /// Tests: counts `readPendingFolderErase()` calls (planner and executor share one read).
    var pendingFolderEraseReads = 0
    /// Tests: counts UUID parses at the `sendOutcome` / `storeOutcome` boundary.
    var sendClientIDParsesForTest = 0 // test seam
    var sendConversationIDParsesForTest = 0 // test seam
    var store: SessionStore? {
        get { scope?.store }
        set { scope?.store = newValue }
        _modify {
            if let s = scope { yield &s.store } else { var scratch: SessionStore? = nil; yield &scratch }
        }
    }
    var provisionalStores: [MessagesStore] {
        get { scope?.provisionalStores ?? [] }
        set { scope?.provisionalStores = newValue }
        _modify {
            if let s = scope { yield &s.provisionalStores } else { var scratch: [MessagesStore] = []; yield &scratch }
        }
    }
    var deviceKey: DeviceKey? {
        get { scope?.deviceKey }
        set { scope?.deviceKey = newValue }
        _modify {
            if let s = scope { yield &s.deviceKey } else { var scratch: DeviceKey? = nil; yield &scratch }
        }
    }
    var own: OwnIdentity? {
        get { scope?.own }
        set { scope?.own = newValue }
        _modify {
            if let s = scope { yield &s.own } else { var scratch: OwnIdentity? = nil; yield &scratch }
        }
    }

    func closeStore() {
        scope?.store?.close()
        store = nil
    }

    // Protocol state, cached from the store.
    var trust: TrustCache { scope?.trust ?? TrustCache() }
    var chains: [ID16: MembershipChain] {
        get { scope?.chains ?? [:] }
        set { scope?.chains = newValue }
        _modify {
            if let s = scope { yield &s.chains } else { var scratch: [ID16: MembershipChain] = [:]; yield &scratch }
        }
    }
    /// Counts the requests whose answers show devices. Never starts again, so one from an ended session is
    /// older than any of this one's.
    private nonisolated let deviceAsks = Atomic(0)
    /// Right before such a request goes: its answer counts by this number, whenever it comes.
    nonisolated func askForDevices() -> Int { deviceAsks.add(1, ordering: .relaxed).newValue }
    var offered: [ID16: (at: UInt64, devices: [ID16: AudiencePlanner.Offered])] {
        get { scope?.offered ?? [:] }
        set { scope?.offered = newValue }
        _modify {
            if let s = scope { yield &s.offered } else { var scratch: [ID16: (at: UInt64, devices: [ID16: AudiencePlanner.Offered])] = [:]; yield &scratch }
        }
    }

    // Loops.
    var booted = false
    /// True only once `bootOnce()` has finished opening the store and reconciling the session.
    private var bootCompleted = false
    private var bootTask: Task<Void, Never>?
    var active = false
    /// `NetworkPath.isFree`: an open chat's large videos may load.
    var networkIsFree = false
    /// Goes up each time Plain leaves the screen: work that failed across a leaving was cut short
    /// by iOS, not refused (`retryLater`).
    var timesLeft = 0
    var galleryLinksRunning = false
    var packageMentionsRunning = false
    var gonePinDrainScheduled = false
    var gonePinDrainAgain = false
    var streamTask: Task<Void, Never>? {
        get { scope?.streamTask }
        set { scope?.streamTask = newValue }
        _modify {
            if let s = scope { yield &s.streamTask } else { var scratch: Task<Void, Never>? = nil; yield &scratch }
        }
    }
    var streamRun: Int {
        get { scope?.streamRun ?? 0 }
        set { scope?.streamRun = newValue }
        _modify {
            if let s = scope { yield &s.streamRun } else { var scratch = 0; yield &scratch }
        }
    }
    var outboxTask: Task<Void, Never>? {
        get { scope?.outboxTask }
        set { scope?.outboxTask = newValue }
        _modify {
            if let s = scope { yield &s.outboxTask } else { var scratch: Task<Void, Never>? = nil; yield &scratch }
        }
    }
    var outboxWake: AsyncStream<Void>.Continuation? {
        get { scope?.outboxWake }
        set { scope?.outboxWake = newValue }
        _modify {
            if let s = scope { yield &s.outboxWake } else { var scratch: AsyncStream<Void>.Continuation? = nil; yield &scratch }
        }
    }
    /// Registered only while a queued countdown action waits on an unsampled clock: the first
    /// sample wakes the outbox, off the main thread.
    var serverTimeObserverID: UUID?
    /// A write failure prevented resetting an `.inFlight` countdown action to `.queued`. Cleared
    /// ONLY after a successful `resetInFlightToQueued` write; retried with bounded backoff and at
    /// the next activation or store-ready event.
    var needsCountdownInFlightReset = false
    var countdownInFlightResetAttempts = 0
    /// For `needsCountdownInFlightReset`.
    var countdownInFlightResetTask: Task<Void, Never>?
    #if DEBUG
    /// Tests: called after each `attemptCountdownInFlightReset` write attempt, with whether it
    /// succeeded.
    var onCountdownInFlightResetAttempt: (@Sendable (Bool) -> Void)?
    /// Tests: called before each lock-timeout retry of `markCountdownTapsLostBestEffortSync`, with
    /// `(retiringEpoch, attempt)`.
    var onCountdownTapRetirementRetry: (@Sendable (Int, Int) async -> Void)?
    /// Tests: fails the next `n` calls to `markCountdownActionInFlight`.
    var countdownMarkInFlightFailuresRemaining = 0
    #endif
    var flushingReports: Bool {
        get { scope?.flushingReports ?? false }
        set { scope?.flushingReports = newValue }
        _modify {
            if let s = scope { yield &s.flushingReports } else { var scratch = false; yield &scratch }
        }
    }
    var reportsInFlight: Set<ID16> {
        get { scope?.reportsInFlight ?? [] }
        set { scope?.reportsInFlight = newValue }
        _modify {
            if let s = scope { yield &s.reportsInFlight } else { var scratch: Set<ID16> = []; yield &scratch }
        }
    }
    var visibleTask: Task<Void, Never>? {
        get { scope?.visibleTask }
        set { scope?.visibleTask = newValue }
        _modify {
            if let s = scope { yield &s.visibleTask } else { var scratch: Task<Void, Never>? = nil; yield &scratch }
        }
    }
    /// The last shown is the one the countdowns ask for.
    var visibleConversations: [ID16] { scope?.visibleConversations ?? [] }
    var visibleConversation: ID16? { visibleConversations.last }
    var connection: MessagesConnection = .offline
    var pushToken: (token: Data, sandbox: Bool)?
    /// The Live Activities push-to-start token: nil until read, `.clear` while Live Activities are
    /// off.
    var activityToken: Wire.PushRegistration.ActivityToken?
    var queueDrains = 0
    /// Queue pages that wait for the next one (`holdQueuePage`), and how many of them are not
    /// applied yet.
    var queueHolds: [UUID: CheckedContinuation<Bool, Never>] = [:]
    var heldQueuePages = 0
    var heldQueuePageWaiters: [CheckedContinuation<Void, Never>] = []
    /// Reads begun in the background that let one in front go first.
    var queueReadsBehind: [UUID: (key: SessionKey, wait: CheckedContinuation<Void, Never>)] = [:]
    /// Reads in front that wait for a page such a read already gets.
    var queueReadsForPageBehind: [UUID: (key: SessionKey, wait: CheckedContinuation<Void, Never>)] = [:]
    /// Since launch. Before that, a pushed card's message may still be on its way.
    var queueCaughtUpOnce = false
    var queueDrainsCompleted = 0
    /// The signed-in account has countdown work: rows, local state, a journal bucket, a card or a
    /// reminder. While `false`, only the countdown effects runner and intake-journal access stay
    /// idle; the store reads and writes that keep data correct always run. Reset on account change
    /// and recomputed from one cheap indexed read at store open and session adoption.
    var countdownWorkLive = false
    /// Weak: no retain cycle through `EngineCountdownFacts`.
    weak var countdownEffectsRunner: CountdownEffectsRunner?
    /// "<sender>/<client>", so one message is shortened once at a time.
    var countdownShortLabelsInFlight: Set<String> = []
    var countdownEffects: CountdownEffectsRunner? { countdownEffectsRunner }
    /// Triggers buffered, in order, while no runner is attached or while a replay or delivery is in
    /// flight.
    var pendingCountdownEffects: [PendingCountdownEffect] = []
    #if DEBUG
    /// Past this, `pendingCountdownEffects` is compacted without loss.
    var countdownEffectsBufferLimit: Int = CountdownChoices.maxBufferedEffectsBeforeAttach
    #endif
    /// `pendingCountdownEffects` overflowed. Survives detach and runner replacement, and clears
    /// only after `handleFullReconcile()` completes on an attached runner with no newer overflow.
    var needsFullReconcile = false
    /// Bumped at each overflow, so an in-flight reconcile never clears a newer one.
    var countdownReconcileEpoch: UInt64 = 0
    /// One serial task delivers the triggers in order, so live events never overtake a replay or
    /// each other.
    var countdownDeliveryTask: Task<Void, Never>?
    /// Bumped when the attached runner changes, so a superseded delivery task stops without
    /// disturbing a newer attach.
    var countdownAttachGeneration: UInt64 = 0
    /// Lets `signOut()`, `deleteAccount()` and `confirmAccountSwitch()` await `handleSignOut`.
    /// Cleared only when the task finishes (if still current), never while a sign-out is still
    /// pending or in flight.
    var lastCountdownSignOutTask: Task<Void, Never>?
    /// On any runner, a superseded one that already popped `.signOut` included.
    var countdownSignOutsInFlight = 0
    /// An earlier task finishing never clears a newer task's handle.
    var countdownSignOutTaskGeneration: UInt64 = 0
    /// Backs `lastCountdownSignOutTask`; finished only once a runner applied every pending and
    /// in-flight sign-out (or in `deinit`).
    var countdownSignOutContinuation: AsyncStream<Void>.Continuation?
    /// Attaches on their way from `MessagesService`, before they enter
    /// `attachCountdownEffects(_:fromServiceHop:)`.
    nonisolated let countdownAttachesInProgress = CountdownAttachCounter()
    /// Callers waiting for a queued countdown sign-out, ONLY while a runner is attached or an
    /// attach is in progress.
    var countdownSignOutCallers: [CheckedContinuation<Void, Never>] = []
    /// The next `lc` per account when no `CountdownIntakeJournal` is attached; seeded above every
    /// `lc` in SQLite.
    var countdownNextLcByAccount: [String: Int64] = [:]
    var pushRegistering = false
    var pushRegisterAgain = false
    var snapshotInputs: SnapshotInputs? {
        get { scope?.snapshotInputs }
        set { scope?.snapshotInputs = newValue }
        _modify {
            if let s = scope { yield &s.snapshotInputs } else { var scratch: SnapshotInputs? = nil; yield &scratch }
        }
    }
    /// Another snapshot write asked meanwhile runs once this one ends, so an older read never lands
    /// after a newer one.
    var snapshotWriting = false
    /// Plain Team's picture for the extensions: the app icon in use, as a PNG
    /// (`setPlainTeamPicture`).
    var plainTeamPicture: Data?
    var snapshotAgain = false
    /// The write after the one under way writes whatever it holds.
    var snapshotForced = false
    /// Of the newest snapshot request; each pass runs bound to it.
    var snapshotRequestKey: SessionKey?
    var processGate: Task<Void, Never>? {
        get { scope?.processGate }
        set { scope?.processGate = newValue }
        _modify {
            if let s = scope { yield &s.processGate } else { var scratch: Task<Void, Never>? = nil; yield &scratch }
        }
    }
    var pendingDelivered: [ID16: [ID16: [ID16]]] {
        get { scope?.pendingDelivered ?? [:] }
        set { scope?.pendingDelivered = newValue }
        _modify {
            if let s = scope { yield &s.pendingDelivered } else { var scratch: [ID16: [ID16: [ID16]]] = [:]; yield &scratch }
        }
    }
    var pendingRead: [ID16: [ID16: [ReadTarget]]] {
        get { scope?.pendingRead ?? [:] }
        set { scope?.pendingRead = newValue }
        _modify {
            if let s = scope { yield &s.pendingRead } else { var scratch: [ID16: [ID16: [ReadTarget]]] = [:]; yield &scratch }
        }
    }
    var draining: Bool {
        get { scope?.draining ?? false }
        set { scope?.draining = newValue }
        _modify {
            if let s = scope { yield &s.draining } else { var scratch = false; yield &scratch }
        }
    }
    var drainAgain: Bool {
        get { scope?.drainAgain ?? false }
        set { scope?.drainAgain = newValue }
        _modify {
            if let s = scope { yield &s.drainAgain } else { var scratch = false; yield &scratch }
        }
    }
    var outboxResting: Bool {
        get { scope?.outboxResting ?? false }
        set { scope?.outboxResting = newValue }
        _modify {
            if let s = scope { yield &s.outboxResting } else { var scratch = false; yield &scratch }
        }
    }
    var pushSentKey: String? {
        get { scope?.pushSentKey }
        set { scope?.pushSentKey = newValue }
        _modify {
            if let s = scope { yield &s.pushSentKey } else { var scratch: String? = nil; yield &scratch }
        }
    }

    // Photos, videos and files (`MessagesEngine+Media`).
    var uploadTasks: [Int64: UploadTask] {
        get { scope?.uploadTasks ?? [:] }
        set { scope?.uploadTasks = newValue }
        _modify {
            if let s = scope { yield &s.uploadTasks } else { var scratch: [Int64: UploadTask] = [:]; yield &scratch }
        }
    }
    var openChatLoads: [Int64: ID16] { scope?.openChatLoads ?? [:] }
    var openChatWaiting: Set<Int64> { Set((scope?.openChatWaits ?? [:]).keys) }
    var loadsShown: [String: LoadShown] { scope?.loadsShown ?? [:] }
    var loadTasks: [Int64: (id: UUID, task: Task<Void, Never>)] {
        get { scope?.loadTasks ?? [:] }
        set { scope?.loadTasks = newValue }
        _modify {
            if let s = scope { yield &s.loadTasks } else { var scratch: [Int64: (id: UUID, task: Task<Void, Never>)] = [:]; yield &scratch }
        }
    }
    var cardImageLoads: Set<Int64> {
        get { scope?.cardImageLoads ?? [] }
        set { scope?.cardImageLoads = newValue }
        _modify {
            if let s = scope { yield &s.cardImageLoads } else { var scratch: Set<Int64> = []; yield &scratch }
        }
    }
    var loadQueue: [Int64] {
        get { scope?.loadQueue ?? [] }
        set { scope?.loadQueue = newValue }
        _modify {
            if let s = scope { yield &s.loadQueue } else { var scratch: [Int64] = []; yield &scratch }
        }
    }
    var transferWake: Task<Void, Never>? {
        get { scope?.transferWake }
        set { scope?.transferWake = newValue }
        _modify {
            if let s = scope { yield &s.transferWake } else { var scratch: Task<Void, Never>? = nil; yield &scratch }
        }
    }
    var transferWakeAt: UInt64 {
        get { scope?.transferWakeAt ?? .max }
        set { scope?.transferWakeAt = newValue }
        _modify {
            if let s = scope { yield &s.transferWakeAt } else { var scratch: UInt64 = .max; yield &scratch }
        }
    }
    var transferShown: [String: Double] {
        get { scope?.transferShown ?? [:] }
        set { scope?.transferShown = newValue }
        _modify {
            if let s = scope { yield &s.transferShown } else { var scratch: [String: Double] = [:]; yield &scratch }
        }
    }
    var transfersRecovered: Bool {
        get { scope?.transfersRecovered ?? false }
        set { scope?.transfersRecovered = newValue }
        _modify {
            if let s = scope { yield &s.transfersRecovered } else { var scratch = false; yield &scratch }
        }
    }
    var pendingAdmissionCount: Int { scope?.pendingAdmissions.count ?? 0 }
    var actsBeingStoredCount: Int { scope?.actsBeingStored ?? 0 }
    var uploadCount: Int { scope?.uploadTasks.count ?? 0 }
    var queuePageRows: Int { scope?.queuePage.rows ?? 0 }
    var historyUploadRows: Int { scope?.historyUpload.rows ?? 0 }
    var cancelledPendingAdmissionCount: Int { scope?.pendingAdmissions.cancelledCount ?? 0 }
    /// An in-memory store's files (tests, previews), removed with this engine.
    nonisolated let scratchFolder = FileManager.default.temporaryDirectory.appending(path: "plain-messages-\(UUID().uuidString)")

    // Share profile.
    var liveCodes: [(n: String, issued: ContinuousClock.Instant)] {
        get { scope?.liveCodes ?? [] }
        set { scope?.liveCodes = newValue }
        _modify {
            if let s = scope { yield &s.liveCodes } else { var scratch: [(n: String, issued: ContinuousClock.Instant)] = []; yield &scratch }
        }
    }
    var nearbyCodes: [(n: String, issued: ContinuousClock.Instant)] {
        get { scope?.nearbyCodes ?? [] }
        set { scope?.nearbyCodes = newValue }
        _modify {
            if let s = scope { yield &s.nearbyCodes } else { var scratch: [(n: String, issued: ContinuousClock.Instant)] = []; yield &scratch }
        }
    }

    // The profile's photo, read once from its file (`MessagesEngine+Profile`).
    var profilePhoto: Data? {
        get { scope?.profilePhoto }
        set { scope?.profilePhoto = newValue }
        _modify {
            if let s = scope { yield &s.profilePhoto } else { var scratch: Data? = nil; yield &scratch }
        }
    }
    var profilePhotoLoaded: Bool {
        get { scope?.profilePhotoLoaded ?? false }
        set { scope?.profilePhotoLoaded = newValue }
        _modify {
            if let s = scope { yield &s.profilePhotoLoaded } else { var scratch = false; yield &scratch }
        }
    }
    var profileSyncing: Bool {
        get { scope?.profileSyncing ?? false }
        set { scope?.profileSyncing = newValue }
        _modify {
            if let s = scope { yield &s.profileSyncing } else { var scratch = false; yield &scratch }
        }
    }
    var accountDataSyncs: Int {
        get { scope?.accountDataSyncs ?? 0 }
        set { scope?.accountDataSyncs = newValue }
        _modify {
            if let s = scope { yield &s.accountDataSyncs } else { var scratch = 0; yield &scratch }
        }
    }
    var connectWorks: Int {
        get { scope?.connectWorks ?? 0 }
        set { scope?.connectWorks = newValue }
        _modify {
            if let s = scope { yield &s.connectWorks } else { var scratch = 0; yield &scratch }
        }
    }
    var profileAgain: Bool {
        get { scope?.profileAgain ?? false }
        set { scope?.profileAgain = newValue }
        _modify {
            if let s = scope { yield &s.profileAgain } else { var scratch = false; yield &scratch }
        }
    }
    var profileReadAt: UInt64? {
        get { scope?.profileReadAt }
        set { scope?.profileReadAt = newValue }
        _modify {
            if let s = scope { yield &s.profileReadAt } else { var scratch: UInt64? = nil; yield &scratch }
        }
    }
    var profileEdits: Int {
        get { scope?.profileEdits ?? 0 }
        set { scope?.profileEdits = newValue }
        _modify {
            if let s = scope { yield &s.profileEdits } else { var scratch = 0; yield &scratch }
        }
    }
    // Profile photos to and from friends (`MessagesEngine+Photos`).
    var photoUploadQueue: [ID16] {
        get { scope?.photoUploadQueue ?? [] }
        set { scope?.photoUploadQueue = newValue }
        _modify {
            if let s = scope { yield &s.photoUploadQueue } else { var scratch: [ID16] = []; yield &scratch }
        }
    }
    var photoUploadsWithMessage: Set<ID16> {
        get { scope?.photoUploadsWithMessage ?? [] }
        set { scope?.photoUploadsWithMessage = newValue }
        _modify {
            if let s = scope { yield &s.photoUploadsWithMessage } else { var scratch: Set<ID16> = []; yield &scratch }
        }
    }
    var photoUploading: Bool {
        get { scope?.photoUploading ?? false }
        set { scope?.photoUploading = newValue }
        _modify {
            if let s = scope { yield &s.photoUploading } else { var scratch = false; yield &scratch }
        }
    }
    var photoFetches: Set<ID16> {
        get { scope?.photoFetches ?? [] }
        set { scope?.photoFetches = newValue }
        _modify {
            if let s = scope { yield &s.photoFetches } else { var scratch: Set<ID16> = []; yield &scratch }
        }
    }
    var groupPhotoRepeats: Set<String> {
        get { scope?.groupPhotoRepeats ?? [] }
        set { scope?.groupPhotoRepeats = newValue }
        _modify {
            if let s = scope { yield &s.groupPhotoRepeats } else { var scratch: Set<String> = []; yield &scratch }
        }
    }
    var groupChangesWaiting: Set<ID16> {
        get { scope?.groupChangesWaiting ?? [] }
        set { scope?.groupChangesWaiting = newValue }
        _modify {
            if let s = scope { yield &s.groupChangesWaiting } else { var scratch: Set<ID16> = []; yield &scratch }
        }
    }
    var groupChangesRefused: Set<ID16> {
        get { scope?.groupChangesRefused ?? [] }
        set { scope?.groupChangesRefused = newValue }
        _modify {
            if let s = scope { yield &s.groupChangesRefused } else { var scratch: Set<ID16> = []; yield &scratch }
        }
    }
    var groupPhotoUploads: [ID16: Bytes32] {
        get { scope?.groupPhotoUploads ?? [:] }
        set { scope?.groupPhotoUploads = newValue }
        _modify {
            if let s = scope { yield &s.groupPhotoUploads } else { var scratch: [ID16: Bytes32] = [:]; yield &scratch }
        }
    }
    var publishRequested: UInt64 {
        get { scope?.publishRequested ?? 0 }
        set { scope?.publishRequested = newValue }
        _modify {
            if let s = scope { yield &s.publishRequested } else { var scratch: UInt64 = 0; yield &scratch }
        }
    }
    var publishCovered: UInt64 {
        get { scope?.publishCovered ?? 0 }
        set { scope?.publishCovered = newValue }
        _modify {
            if let s = scope { yield &s.publishCovered } else { var scratch: UInt64 = 0; yield &scratch }
        }
    }
    var publishPump: Task<Void, Never>? {
        get { scope?.publishPump }
        set { scope?.publishPump = newValue }
        _modify {
            if let s = scope { yield &s.publishPump } else { var scratch: Task<Void, Never>? = nil; yield &scratch }
        }
    }
    var publishWaiters: [(target: UInt64, done: CheckedContinuation<Void, Never>)] {
        get { scope?.publishWaiters ?? [] }
        set { scope?.publishWaiters = newValue }
        _modify {
            if let s = scope { yield &s.publishWaiters } else { var scratch: [(target: UInt64, done: CheckedContinuation<Void, Never>)] = []; yield &scratch }
        }
    }
    /// Tests: called in each round of `publishAll` before its read (false: the read fails) and
    /// between its read and its lists going out.
    var publishHook: (@Sendable (PublishStage) async -> Bool)?
    func setPublishHook(_ hook: (@Sendable (PublishStage) async -> Bool)?) { publishHook = hook }
    /// Tests: called in a sweep between its read of what names the files and its removals.
    var sweepHook: (@Sendable () async -> Void)?
    func setSweepHook(_ hook: (@Sendable () async -> Void)?) { sweepHook = hook }
    /// Tests: called right after an applied change commits and publishes `.messagesCommitted`,
    /// before post-commit async work.
    var applyAfterCommit: (@Sendable () async -> Void)?
    func setApplyAfterCommit(_ hook: (@Sendable () async -> Void)?) { applyAfterCommit = hook }
    /// Tests: called in `processNow` right before each row is handled.
    var queueRowBeforeHandle: (@Sendable () async -> Void)?
    func setQueueRowBeforeHandle(_ hook: (@Sendable () async -> Void)?) { queueRowBeforeHandle = hook }
    /// Tests: called in `applyBody` right after its committing write returns.
    var applyAfterWrite: (@Sendable () async -> Void)?
    func setApplyAfterWrite(_ hook: (@Sendable () async -> Void)?) { applyAfterWrite = hook }
    #if DEBUG
    /// Tests: called in `removeStoreFiles` right before the removal.
    var beforeRemoveStoreFiles: (@Sendable () -> Void)?
    func setBeforeRemoveStoreFiles(_ hook: (@Sendable () -> Void)?) { beforeRemoveStoreFiles = hook }
    /// Tests: called inside a history batch's transaction right before `history.cursor` is written
    /// (throwing rolls it back). Unlike `applyAfterCommit` and `applyAfterWrite`, this does not
    /// disable batching.
    var historyBatchBeforeCommitForTest: (@Sendable () throws -> Void)?
    func setHistoryBatchBeforeCommitForTest(_ hook: (@Sendable () throws -> Void)?) {
        historyBatchBeforeCommitForTest = hook
    }
    /// Tests: called inside a queue batch's transaction right before returning (throwing rolls it
    /// back). Unlike `queueRowBeforeHandle`, `applyAfterCommit` and `applyAfterWrite`, this does
    /// not disable batching.
    var queueBatchBeforeCommitForTest: (@Sendable () throws -> Void)?
    func setQueueBatchBeforeCommitForTest(_ hook: (@Sendable () throws -> Void)?) {
        queueBatchBeforeCommitForTest = hook
    }
    /// Tests: called after a row is staged into a batch, without disabling batching.
    var queueBatchAfterStageForTest: (@Sendable (Int) async -> Void)?
    func setQueueBatchAfterStageForTest(_ hook: (@Sendable (Int) async -> Void)?) {
        queueBatchAfterStageForTest = hook
    }
    /// Tests: called when a drain has read its place and not yet asked.
    var queuePlaceReadForTest: (@Sendable () async -> Void)?
    func setQueuePlaceReadForTest(_ hook: (@Sendable () async -> Void)?) { queuePlaceReadForTest = hook }
    /// Tests: called when a page is applied, before a drain acts on a queue that began again.
    var queuePageAppliedForTest: (@Sendable () async -> Void)?
    func setQueuePageAppliedForTest(_ hook: (@Sendable () async -> Void)?) { queuePageAppliedForTest = hook }
    /// Tests: a wake's limit passes when this returns.
    var awayLimitForTest: (@Sendable () async -> Void)?
    func setAwayLimitForTest(_ wait: (@Sendable () async -> Void)?) { awayLimitForTest = wait }
    /// Tests: how many pages began to wait for the next.
    var queueHoldsBegunForTest = 0
    #endif
    /// Tests: called in `enroll` after its first store write commits, before the live check.
    var enrollAfterStoreWrite: (@Sendable () async -> Void)?
    func setEnrollAfterStoreWrite(_ hook: (@Sendable () async -> Void)?) { enrollAfterStoreWrite = hook }
    /// Tests: called in `storeMedia` during the detached staging copy, before the admission write.
    var stagingHook: (@Sendable () async -> Void)?
    func setStagingHook(_ hook: (@Sendable () async -> Void)?) { stagingHook = hook }
    /// Tests: called in `storeMedia` right before submitting its admission write.
    var admissionWriteSubmittedForTest: (@Sendable () -> Void)?
    func setAdmissionWriteSubmittedForTest(_ hook: (@Sendable () -> Void)?) { admissionWriteSubmittedForTest = hook }
    /// Tests: called inside the admission transaction right before `claimCommit()`.
    var admissionWriteBeforeClaimForTest: (@Sendable () -> Void)?
    func setAdmissionWriteBeforeClaimForTest(_ hook: (@Sendable () -> Void)?) { admissionWriteBeforeClaimForTest = hook }
    /// Tests: called inside the admission transaction right after `claimCommit()` succeeds, before
    /// files move or rows are inserted.
    var admissionWriteAfterClaimForTest: (@Sendable () -> Void)?
    func setAdmissionWriteAfterClaimForTest(_ hook: (@Sendable () -> Void)?) { admissionWriteAfterClaimForTest = hook }
    /// Tests: called during a send's first reads, before it writes.
    var sendReadHookForTest: (@Sendable (SendReadStage) async -> Void)?
    func setSendReadHookForTest(_ hook: (@Sendable (SendReadStage) async -> Void)?) { sendReadHookForTest = hook }
    /// Tests: called right before Undo Send or a local Delete submits its write.
    var durableCancelSubmittedForTest: (@Sendable () -> Void)?
    func setDurableCancelSubmittedForTest(_ hook: (@Sendable () -> Void)?) { durableCancelSubmittedForTest = hook }
    /// Tests: called in `bootOnce()` after `booted` becomes true, before the store opens.
    var bootBeforeStoreOpenHookForTest: (@Sendable () async -> Void)?
    func setBootBeforeStoreOpenHookForTest(_ hook: (@Sendable () async -> Void)?) { bootBeforeStoreOpenHookForTest = hook }
    /// Tests: called in `AttachmentCipher.openFile` after hashing the source, before its
    /// destination is created.
    var decryptBeforeCreateHook: (@Sendable () -> Void)?
    func setDecryptBeforeCreateHook(_ hook: (@Sendable () -> Void)?) { decryptBeforeCreateHook = hook }
    /// Tests: called when a download that reached decryption finishes.
    var decryptAfterFinishForTest: (@Sendable () -> Void)?
    func setDecryptAfterFinishForTest(_ hook: (@Sendable () -> Void)?) { decryptAfterFinishForTest = hook }
    /// Tests: stands in for `MediaPreparer.prepareVideo` (source, staging folder).
    var prepareVideoForTest: (@Sendable (URL, URL) async throws -> MediaPreparer.Prepared)? // test seam
    func setPrepareVideoForTest(_ work: (@Sendable (URL, URL) async throws -> MediaPreparer.Prepared)?) { prepareVideoForTest = work } // test seam
    /// Tests: called in `MediaPreparer.preparePhoto` before its destination is created.
    var prepareBeforeCreateHook: (@Sendable () -> Void)? // test seam
    func setPrepareBeforeCreateHook(_ hook: (@Sendable () -> Void)?) { prepareBeforeCreateHook = hook } // test seam
    /// Tests: called in `MediaPreparer.preparePhoto` right after its destination is finished.
    var prepareAfterCreateHook: (@Sendable () -> Void)? // test seam
    func setPrepareAfterCreateHook(_ hook: (@Sendable () -> Void)?) { prepareAfterCreateHook = hook } // test seam
    /// Tests: called with the folder of parts between the two steps that start an object over.
    var incomingStartsOverForTest: (@Sendable (URL) -> Void)? // test seam
    func setIncomingStartsOverForTest(_ hook: (@Sendable (URL) -> Void)?) { incomingStartsOverForTest = hook } // test seam
    /// Tests: the folder of parts can't be kept out of the backup.
    var incomingIsBackedUpForTest = false // test seam
    func setIncomingIsBackedUpForTest(_ value: Bool) { incomingIsBackedUpForTest = value } // test seam
    /// Tests: a download's look at its row fails.
    var incomingRowFailsForTest = false // test seam
    func setIncomingRowFailsForTest(_ value: Bool) { incomingRowFailsForTest = value } // test seam
    /// Tests: called when a file is here whole, before it is opened.
    var incomingBeforeOpenForTest: (@Sendable () async -> Void)? // test seam
    func setIncomingBeforeOpenForTest(_ hook: (@Sendable () async -> Void)?) { incomingBeforeOpenForTest = hook } // test seam
    /// Tests: called when a photo or file is sealed, before its reserve.
    var uploadSealedForTest: (@Sendable () async -> Void)? // test seam
    func setUploadSealedForTest(_ hook: (@Sendable () async -> Void)?) { uploadSealedForTest = hook } // test seam
    /// Tests: called when a part is read from the sealed file, before it is sent.
    var partReadForTest: (@Sendable () async -> Void)? // test seam
    func setPartReadForTest(_ hook: (@Sendable () async -> Void)?) { partReadForTest = hook } // test seam
    /// Tests: called when a message's upload is stored as failed, before its task ends.
    var uploadFailedForTest: (@Sendable () async -> Void)? // test seam
    func setUploadFailedForTest(_ hook: (@Sendable () async -> Void)?) { uploadFailedForTest = hook } // test seam
    /// Tests: called when an upload that reached media preparation finishes.
    var prepareAfterFinishForTest: (@Sendable () -> Void)? // test seam
    func setPrepareAfterFinishForTest(_ hook: (@Sendable () -> Void)?) { prepareAfterFinishForTest = hook } // test seam
    /// Tests: called after an upload progress callback finishes its `inSession` check.
    var uploadProgressHandledForTest: (@Sendable (Double) async -> Void)?
    func setUploadProgressHandledForTest(_ hook: (@Sendable (Double) async -> Void)?) { uploadProgressHandledForTest = hook }
    /// Tests: called during damaged-ledger recovery right before step 3's erase.
    var ledgerRecoveryBeforeEraseForTest: (@Sendable () async -> Void)? // test seam
    func setLedgerRecoveryBeforeEraseForTest(_ hook: (@Sendable () async -> Void)?) { ledgerRecoveryBeforeEraseForTest = hook } // test seam
    #if DEBUG
    /// Tests: called right after recovery step 2's `.damaged` rename. `true` stops there, as a
    /// crash would.
    var ledgerRecoveryAbortAfterMoveForTest: (@Sendable () async -> Bool)? // test seam
    func setLedgerRecoveryAbortAfterMoveForTest(_ hook: (@Sendable () async -> Bool)?) { ledgerRecoveryAbortAfterMoveForTest = hook } // test seam
    /// Tests: every wait a history retry was scheduled with, in order.
    var historyRetryDelaysForTest: [TimeInterval] = [] // test seam
    func historyRetryDelaysRecorded() -> [TimeInterval] { historyRetryDelaysForTest } // test seam
    /// Tests: every wait a rate-limited history read was retried after, in order.
    var historyReadLimitDelaysForTest: [TimeInterval] = [] // test seam
    func historyReadLimitDelaysRecorded() -> [TimeInterval] { historyReadLimitDelaysForTest } // test seam
    /// Tests only: whether this session stopped its history retries (HistoryRetry). // test seam
    func historyRetryStoppedForTest() -> Bool { scope?.historyRetry.stopped ?? false } // test seam
    /// Tests only: whether this session's history stop is terminal (HistoryRetry). // test seam
    func historyRetryTerminalForTest() -> Bool { scope?.historyRetry.terminal ?? false } // test seam
    func historyReadPassesForTest() -> UInt64 { scope?.historyReadPasses ?? 0 } // test seam
    /// Tests: stops this session's history retries as a busy spell past the last wait would.
    func stopHistoryRetriesForTest() { // test seam
        guard let s = scope else { return }
        let busy = DatabaseError(resultCode: SQLITE_BUSY)
        while !s.historyRetry.stopped { if s.historyRetry.failed(busy, fileGone: false, pass: .flush) == .waiting { s.historyRetry.timerFired(.flush) } }
    } // test seam
    #endif
    var photosPublished: [String: ProfilePhotoFile]? {
        get { scope?.photosPublished }
        set { scope?.photosPublished = newValue }
        _modify {
            if let s = scope { yield &s.photosPublished } else { var scratch: [String: ProfilePhotoFile]? = nil; yield &scratch }
        }
    }
    var photoCheckAt: UInt64? {
        get { scope?.photoCheckAt }
        set { scope?.photoCheckAt = newValue }
        _modify {
            if let s = scope { yield &s.photoCheckAt } else { var scratch: UInt64? = nil; yield &scratch }
        }
    }

    // Account data (docs/messages-account-data.md): the keys, the settings record as last
    // applied, and the loops that keep the settings and the history log in step.
    var dataKeys: AccountData.Keys? {
        get { scope?.dataKeys }
        set { scope?.dataKeys = newValue }
        _modify {
            if let s = scope { yield &s.dataKeys } else { var scratch: AccountData.Keys? = nil; yield &scratch }
        }
    }
    var lastSettings: [String: Any]? {
        get { scope?.lastSettings }
        set { scope?.lastSettings = newValue }
        _modify {
            if let s = scope { yield &s.lastSettings } else { var scratch: [String: Any]? = nil; yield &scratch }
        }
    }
    /// Held by the account's session: a pin of another account still finishing after a switch moves
    /// nothing of this one's.
    var lastGalleryPinMs: UInt64 {
        get { scope?.lastGalleryPinMs ?? 0 }
        set { scope?.lastGalleryPinMs = newValue }
    }
    #if DEBUG
    /// Tests: runs in `setGalleryPinned` right after the unpin's local-only lookup.
    var galleryPinAfterLookupForTest: (@Sendable () async -> Void)? // test seam
    func setGalleryPinAfterLookupForTest(_ work: (@Sendable () async -> Void)?) { galleryPinAfterLookupForTest = work } // test seam
    /// Tests: runs in `setGalleryPinned` right before a pin takes its time.
    var galleryPinBeforeClockForTest: (@Sendable () async -> Void)? // test seam
    func setGalleryPinBeforeClockForTest(_ work: (@Sendable () async -> Void)?) { galleryPinBeforeClockForTest = work } // test seam
    #endif
    var settingsSyncing: Bool {
        get { scope?.settingsSyncing ?? false }
        set { scope?.settingsSyncing = newValue }
        _modify {
            if let s = scope { yield &s.settingsSyncing } else { var scratch = false; yield &scratch }
        }
    }
    var settingsAgain: Bool {
        get { scope?.settingsAgain ?? false }
        set { scope?.settingsAgain = newValue }
        _modify {
            if let s = scope { yield &s.settingsAgain } else { var scratch = false; yield &scratch }
        }
    }
    var settingsPasses: UInt64 {
        get { scope?.settingsPasses ?? 0 }
        set { scope?.settingsPasses = newValue }
        _modify {
            if let s = scope { yield &s.settingsPasses } else { var scratch: UInt64 = 0; yield &scratch }
        }
    }
    var settingsWaiters: [(pass: UInt64, done: CheckedContinuation<Bool, Never>)] {
        get { scope?.settingsWaiters ?? [] }
        set { scope?.settingsWaiters = newValue }
        _modify {
            if let s = scope { yield &s.settingsWaiters } else { var scratch: [(pass: UInt64, done: CheckedContinuation<Bool, Never>)] = []; yield &scratch }
        }
    }
    var historyFlushing: Bool {
        get { scope?.historyFlushing ?? false }
        set { scope?.historyFlushing = newValue }
        _modify {
            if let s = scope { yield &s.historyFlushing } else { var scratch = false; yield &scratch }
        }
    }
    var historyFlushAgain: Bool {
        get { scope?.historyFlushAgain ?? false }
        set { scope?.historyFlushAgain = newValue }
        _modify {
            if let s = scope { yield &s.historyFlushAgain } else { var scratch = false; yield &scratch }
        }
    }
    var historyFlushPasses: UInt64 {
        get { scope?.historyFlushPasses ?? 0 }
        set { scope?.historyFlushPasses = newValue }
        _modify {
            if let s = scope { yield &s.historyFlushPasses } else { var scratch: UInt64 = 0; yield &scratch }
        }
    }
    var historyFlushWaiters: [(pass: UInt64, done: CheckedContinuation<Void, Never>)] {
        get { scope?.historyFlushWaiters ?? [] }
        set { scope?.historyFlushWaiters = newValue }
        _modify {
            if let s = scope { yield &s.historyFlushWaiters } else { var scratch: [(pass: UInt64, done: CheckedContinuation<Void, Never>)] = []; yield &scratch }
        }
    }
    var historyReading: Bool {
        get { scope?.historyReading ?? false }
        set { scope?.historyReading = newValue }
        _modify {
            if let s = scope { yield &s.historyReading } else { var scratch = false; yield &scratch }
        }
    }
    var historyReadAgain: Bool {
        get { scope?.historyReadAgain ?? false }
        set { scope?.historyReadAgain = newValue }
        _modify {
            if let s = scope { yield &s.historyReadAgain } else { var scratch = false; yield &scratch }
        }
    }
    var historyReadPasses: UInt64 {
        get { scope?.historyReadPasses ?? 0 }
        set { scope?.historyReadPasses = newValue }
        _modify {
            if let s = scope { yield &s.historyReadPasses } else { var scratch: UInt64 = 0; yield &scratch }
        }
    }
    var historyReadWaiters: [(pass: UInt64, done: CheckedContinuation<Bool, Never>)] {
        get { scope?.historyReadWaiters ?? [] }
        set { scope?.historyReadWaiters = newValue }
        _modify {
            if let s = scope { yield &s.historyReadWaiters } else { var scratch: [(pass: UInt64, done: CheckedContinuation<Bool, Never>)] = []; yield &scratch }
        }
    }
    var historyFlushScheduled: Bool {
        scope?.historyFlushScheduled ?? false
    }
    var historyRefreshed: Set<ID16> {
        get { scope?.historyRefreshed ?? [] }
        set { scope?.historyRefreshed = newValue }
        _modify {
            if let s = scope { yield &s.historyRefreshed } else { var scratch: Set<ID16> = []; yield &scratch }
        }
    }

    // Sign-in and enrollment in progress.
    /// Bumped whenever the vault is emptied: an answer that left before never writes into it after
    /// (`checkEndedAccount`).
    var vaultGeneration = 0
    var enrollTask: Task<Void, any Error>? {
        get { scope?.enrollTask }
        set { scope?.enrollTask = newValue }
        _modify {
            if let s = scope { yield &s.enrollTask } else { var scratch: Task<Void, any Error>? = nil; yield &scratch }
        }
    }
    var setupStep: MessagesSetupStep {
        get { scope?.setupStep ?? .publishing }
        set { scope?.setupStep = newValue }
        _modify {
            if let s = scope { yield &s.setupStep } else { var scratch: MessagesSetupStep = .publishing; yield &scratch }
        }
    }
    var keyWanted: (account: ID16, key: Bytes32)? {
        get { scope?.keyWanted }
        set { scope?.keyWanted = newValue }
        _modify {
            if let s = scope { yield &s.keyWanted } else { var scratch: (account: ID16, key: Bytes32)? = nil; yield &scratch }
        }
    }
    var keyWatch: Task<Void, Never>? {
        get { scope?.keyWatch }
        set { scope?.keyWatch = newValue }
        _modify {
            if let s = scope { yield &s.keyWatch } else { var scratch: Task<Void, Never>? = nil; yield &scratch }
        }
    }
    var enrollRetry: Task<Void, Never>? {
        get { scope?.enrollRetry }
        set { scope?.enrollRetry = newValue }
        _modify {
            if let s = scope { yield &s.enrollRetry } else { var scratch: Task<Void, Never>? = nil; yield &scratch }
        }
    }
    var joins: JoinEngineState {
        get { scope?.joins ?? JoinEngineState() }
        set { scope?.joins = newValue }
        _modify {
            if let s = scope { yield &s.joins } else { var scratch = JoinEngineState(); yield &scratch }
        }
    }
    /// Until read or signed in again. Kept here too because an account deleted elsewhere leaves no
    /// session to keep it in.
    var endNotice: MessagesSessionEnd?
    /// 426: it stays so until Plain is updated (a new process).
    var updateRequired = false
    var deletingAccount: Bool {
        get { scope?.deletingAccount ?? false }
        set { scope?.deletingAccount = newValue }
        _modify {
            if let s = scope { yield &s.deletingAccount } else { var scratch = false; yield &scratch }
        }
    }
    /// Sign-outs the server has not confirmed, when there is no folder (tests).
    var memorySignOuts: [String] = []
    /// Tokens the server last said are live, or live signed-out tokens whose pending sign-out could
    /// not be persisted yet (`AccountLifecycle.State`).
    var liveTokens: Set<ID16> = []
    /// When there is no folder (tests).
    var memoryPendingDeletes: [ID16: AccountLifecycle.PendingDelete] = [:]
    /// Kept in step with disk, so `accountState` and boot never show "Sign in again" for a deleted
    /// account whose stale `session.json` failed to unlink.
    var cachedPendingDeletes: [ID16: AccountLifecycle.PendingDelete] = [:]
    /// When there is no folder (tests).
    var memoryPendingFolderErase = false
    /// Kept in step with disk, so `accountState` and boot never show an interrupted switch or erase
    /// as live or "Sign in again".
    var cachedPendingFolderErase = false
    /// Reading or decoding `session.json` failed: local file ownership is unknown, so store open
    /// and adoption stay blocked, no erase is planned, and `reconcileSessionItem()` retries.
    var sessionFileUnreadable = false
    /// The Keychain `.session` read threw: the session's standing is unknown (not ended), and
    /// `AccountLifecycle` hears `.sessionItem` is unreadable.
    var sessionItemUnreadable = false
    /// Reading Keychain `.deviceKey` threw: unknown rather than missing, so
    /// `reconcileSessionItem()` retries opening the existing store instead of re-enrolling as a new
    /// device.
    var deviceKeyUnreadable = false
    /// Opening or reading the enrolled store threw something other than a mismatch: retried instead
    /// of re-enrolling.
    var storeOpenUnreadable = false
    /// Delete state is unknown, so boot stays in `.loading` and `reconcileSessionItem()` retries
    /// before opening or adopting.
    var pendingDeletesUnreadable = false
    /// Folder-erase state is unknown, so boot stays in `.loading` (never `.signedOut`) and
    /// `reconcileSessionItem()` retries.
    var pendingFolderEraseUnreadable = false
    /// Folder state is unknown, so boot stays in `.loading` (never `.signedOut` or an ownerless
    /// erase) and `reconcileSessionItem()` retries.
    var localFilesUnreadable = false
    /// Whether the booted session is an interrupted Sign Out could not be read: store open and
    /// resume wait until it can.
    var pendingSignOutsUnreadable = false
    /// Whose Sign Out is remembered but could not finish yet. Stored durably in
    /// `pending-signout-intent`, and cleared only after its durable removal succeeds.
    var cachedPendingSignOutIntent: PendingSignOutIntent? = nil
    /// `pending-signout-intent` when there is no folder (tests).
    var memoryPendingSignOutIntent: PendingSignOutIntent? = nil
    /// A durable removal of `pending-signout-intent` failed: retried on the next activation or
    /// launch, without acting on the stale marker for any session.
    var pendingSignOutIntentClearOwed = false
    /// Counts `clearPendingSignOutIntent()`, so a suspended Sign Out attempt never re-arms an
    /// intent that was cleared meanwhile.
    var pendingSignOutIntentClears: UInt64 = 0
    /// Fail closed in `.loading` and retry in `reconcileSessionItem()`.
    var pendingSignOutIntentUnreadable = false
    /// Steps still owed after a remembered Sign Out or erase, retried at every activation and
    /// launch until all succeed.
    struct SharedSignOutInvalidation: Equatable, Sendable {
        var tokenID: ID16?
        var knownGeneration: UInt64?
        var signOutMarkNeedsPublish: Bool
        var sessionFileNeedsWrite: Bool
        var trustSnapshotNeedsRemoval: Bool

        var isComplete: Bool {
            !signOutMarkNeedsPublish && !sessionFileNeedsWrite && !trustSnapshotNeedsRemoval
        }
    }

    var sharedSignOutInvalidation: SharedSignOutInvalidation? = nil
    /// `flushBeforeSignOut` runs within their wait window: only these pass the API token fence.
    var activeSignOutRetryFlushes: Set<UUID> = []
    var signOutFlushTask: Task<Void, Never>?
    /// Tests: `publishInitialState` calls running.
    var initialStatePublicationsUnderWay = 0 // test seam
    var pendingSignOutIntentTask: Task<Void, Never>?
    var reconcileTask: Task<Void, Never>?
    /// Last erased by a `deleteAccountKey: true` erase, so `deleteAccount()`'s `catch` treats an
    /// erasure as its own only when it erased the exact session that asked.
    var lastDeletedSession: (account: ID16, key: SessionKey)?
    /// So concurrent passes never sign out the same token twice.
    var signingOutIDs: Set<ID16> = []
    /// Serializes local lifecycle transitions on this engine, FIFO (`AccountLifecycle`).
    let lifecycleGateID = UUID()
    var lifecycleGateHeld = false
    var lifecycleGateWaiters: [CheckedContinuation<Void, Never>] = []
    /// `forget-joined-key` when there is no folder (tests).
    var joinedToForgetInMemory: Set<String> = []
    /// Files whose damage was already counted this boot: each count advances at most once per boot.
    var ledgerDamageCountedThisBoot: Set<String> = []
    /// Reading `ledger-damage-count.json` failed this boot: no count is changed or rewritten for
    /// the rest of it.
    var ledgerDamageCountUnreadableThisBoot = false
    /// `SignOutLeftovers` by id, when there is no folder (tests).
    var memoryLeftovers: [String: Data] = [:]
    /// `later-<hex>.json` per account, when there is no folder (tests).
    var memoryLaterLeftovers: [String: Data] = [:]
    /// At most one pass at a time.
    var flushingSessionLeftovers = false
    var blockChanges: Int {
        get { scope?.blockChanges ?? 0 }
        set { scope?.blockChanges = newValue }
        _modify {
            if let s = scope { yield &s.blockChanges } else { var scratch = 0; yield &scratch }
        }
    }
    var blocksInFlight: Int {
        get { scope?.blocksInFlight ?? 0 }
        set { scope?.blocksInFlight = newValue }
        _modify {
            if let s = scope { yield &s.blocksInFlight } else { var scratch = 0; yield &scratch }
        }
    }
    var blocksSync: Task<Bool, Never>? {
        get { scope?.blocksSync }
        set { scope?.blocksSync = newValue }
        _modify {
            if let s = scope { yield &s.blocksSync } else { var scratch: Task<Bool, Never>? = nil; yield &scratch }
        }
    }
    var blocksSyncAgain: Bool {
        get { scope?.blocksSyncAgain ?? false }
        set { scope?.blocksSyncAgain = newValue }
        _modify {
            if let s = scope { yield &s.blocksSyncAgain } else { var scratch = false; yield &scratch }
        }
    }
    /// Tests: runs in `syncBlocks` after its sync ended, before the caller gets the answer.
    var blocksSyncAfterWait: (@Sendable () async -> Void)?
    func setBlocksSyncAfterWait(_ work: (@Sendable () async -> Void)?) { blocksSyncAfterWait = work }
    /// A block list sync that could not finish goes again at the next connect, and after a rest
    /// when this phone's storage failed (`blocksRetry`). Kept in the session file, not the store,
    /// so a relaunch keeps it even when the store's reads were failing.
    var blocksSyncOwed: Bool {
        get { scope?.stored?.blocksSyncOwed == true }
        set {
            // Storage that failed the store may fail the session file too: written again while the
            // file does not hold it yet.
            guard let s = scope, s.stored != nil, (s.stored?.blocksSyncOwed == true) != newValue || !s.blocksOwedSaved else { return }
            s.stored?.blocksSyncOwed = newValue ? true : nil
            s.blocksOwedSaved = saveSession()
            // Whatever the network does next, the write goes again until it holds.
            if newValue, !s.blocksOwedSaved { scheduleBlocksRetry() }
        }
    }
    var blocksOwedSaved: Bool {
        get { scope?.blocksOwedSaved ?? true }
        set { scope?.blocksOwedSaved = newValue }
        _modify {
            if let s = scope { yield &s.blocksOwedSaved } else { var scratch = true; yield &scratch }
        }
    }
    var blocksRetry: Task<Void, Never>? {
        get { scope?.blocksRetry }
        set { scope?.blocksRetry = newValue }
        _modify {
            if let s = scope { yield &s.blocksRetry } else { var scratch: Task<Void, Never>? = nil; yield &scratch }
        }
    }
    /// Passes run one after another, and an enrollment waits for them (a reinstall's old entry must
    /// read as signed out first).
    var signOutTask: Task<Void, Never>?
    /// Enrollments that wait for those passes.
    var signInsWaiting = 0
    var leavingTask: Task<Void, Never>?
    var prekeyUpkeep: Bool {
        get { scope?.prekeyUpkeep ?? false }
        set { scope?.prekeyUpkeep = newValue }
        _modify {
            if let s = scope { yield &s.prekeyUpkeep } else { var scratch = false; yield &scratch }
        }
    }
    /// "Sign in again" that reached another account: held until the person confirms, bound to the
    /// session that started the sign-in, with an id so each can be claimed at most once before any
    /// suspension.
    struct PendingSwitch: Sendable {
        let id: UUID
        let signedIn: AuthWire.SignedIn
        let method: SignInMethod
        let suggestedName: String?
        let originKey: SessionKey

        init(
            id: UUID = UUID(),
            signedIn: AuthWire.SignedIn,
            method: SignInMethod,
            suggestedName: String?,
            originKey: SessionKey
        ) {
            self.id = id
            self.signedIn = signedIn
            self.method = method
            self.suggestedName = suggestedName
            self.originKey = originKey
        }
    }
    var pendingSwitch: PendingSwitch?
    /// Claimed by a `confirmAccountSwitch()` under way, and whether a `cancelAccountSwitch()`
    /// arrived meanwhile.
    var claimingSwitches: [UUID: (originKey: SessionKey, cancelled: Bool)] = [:]
    var signupTicket: String?
    var passkeyPurposes: [String: AuthPurpose] = [:]
    var staged: [String: StagedCheck] {
        get { scope?.staged ?? [:] }
        set { scope?.staged = newValue }
        _modify {
            if let s = scope { yield &s.staged } else { var scratch: [String: StagedCheck] = [:]; yield &scratch }
        }
    }
    var acceptsWhileCreating: Set<ID16> {
        get { scope?.acceptsWhileCreating ?? [] }
        set { scope?.acceptsWhileCreating = newValue }
        _modify {
            if let s = scope { yield &s.acceptsWhileCreating } else { var scratch: Set<ID16> = []; yield &scratch }
        }
    }
    var acceptsWhileSending: Set<ID16> {
        get { scope?.acceptsWhileSending ?? [] }
        set { scope?.acceptsWhileSending = newValue }
        _modify {
            if let s = scope { yield &s.acceptsWhileSending } else { var scratch: Set<ID16> = []; yield &scratch }
        }
    }
    var acceptCounts: [ID16: Int] {
        get { scope?.acceptCounts ?? [:] }
        set { scope?.acceptCounts = newValue }
        _modify {
            if let s = scope { yield &s.acceptCounts } else { var scratch: [ID16: Int] = [:]; yield &scratch }
        }
    }
    var requestRecheckRunning: Bool {
        get { scope?.requestRecheckRunning ?? false }
        set { scope?.requestRecheckRunning = newValue }
        _modify {
            if let s = scope { yield &s.requestRecheckRunning } else { var scratch = false; yield &scratch }
        }
    }
    var requestRecheckAgain: Bool {
        get { scope?.requestRecheckAgain ?? false }
        set { scope?.requestRecheckAgain = newValue }
        _modify {
            if let s = scope { yield &s.requestRecheckAgain } else { var scratch = false; yield &scratch }
        }
    }
    var requestRecheckOffset: Int {
        get { scope?.requestRecheckOffset ?? 0 }
        set { scope?.requestRecheckOffset = newValue }
        _modify {
            if let s = scope { yield &s.requestRecheckOffset } else { var scratch = 0; yield &scratch }
        }
    }
    /// This phone passed the day from which an accept needs proof (`acceptNeedsProof`): never false
    /// again after, for any account on it. `Read`: its file was looked for; `Kept`: it is written.
    var acceptLatched = false
    var acceptLatchRead = false
    var acceptLatchKept = false
    /// Tests move it.
    var acceptProofFrom = FixedChoices.messagesAcceptProofRequiredFromMs
    var owedAcceptsRunning: Bool {
        get { scope?.owedAcceptsRunning ?? false }
        set { scope?.owedAcceptsRunning = newValue }
        _modify {
            if let s = scope { yield &s.owedAcceptsRunning } else { var scratch = false; yield &scratch }
        }
    }
    var listHistoryDone: Set<ID16> {
        get { scope?.listHistoryDone ?? [] }
        set { scope?.listHistoryDone = newValue }
        _modify {
            if let s = scope { yield &s.listHistoryDone } else { var scratch: Set<ID16> = []; yield &scratch }
        }
    }
    var listHistoryFetches: [ID16: Task<Bool, Never>] {
        get { scope?.listHistoryFetches ?? [:] }
        set { scope?.listHistoryFetches = newValue }
        _modify {
            if let s = scope { yield &s.listHistoryFetches } else { var scratch: [ID16: Task<Bool, Never>] = [:]; yield &scratch }
        }
    }

    // Typing indicators (`MessagesEngine+Typing`). Memory only: nothing about typing is stored.
    var typingOut: [ID16: TypingOut] {
        get { scope?.typingOut ?? [:] }
        set { scope?.typingOut = newValue }
        _modify {
            if let s = scope { yield &s.typingOut } else { var scratch: [ID16: TypingOut] = [:]; yield &scratch }
        }
    }
    var typingIn: [ID16: [ID16: TypingIn]] {
        get { scope?.typingIn ?? [:] }
        set { scope?.typingIn = newValue }
        _modify {
            if let s = scope { yield &s.typingIn } else { var scratch: [ID16: [ID16: TypingIn]] = [:]; yield &scratch }
        }
    }
    var typingSeen: [TypingSource: UInt64] {
        get { scope?.typingSeen ?? [:] }
        set { scope?.typingSeen = newValue }
        _modify {
            if let s = scope { yield &s.typingSeen } else { var scratch: [TypingSource: UInt64] = [:]; yield &scratch }
        }
    }
    var typingExpiry: Task<Void, Never>? {
        get { scope?.typingExpiry }
        set { scope?.typingExpiry = newValue }
        _modify {
            if let s = scope { yield &s.typingExpiry } else { var scratch: Task<Void, Never>? = nil; yield &scratch }
        }
    }
    var typingExpiryRun: Int {
        get { scope?.typingExpiryRun ?? 0 }
        set { scope?.typingExpiryRun = newValue }
        _modify {
            if let s = scope { yield &s.typingExpiryRun } else { var scratch = 0; yield &scratch }
        }
    }
    var typingListReads: [ID16: UInt64] {
        get { scope?.typingListReads ?? [:] }
        set { scope?.typingListReads = newValue }
        _modify {
            if let s = scope { yield &s.typingListReads } else { var scratch: [ID16: UInt64] = [:]; yield &scratch }
        }
    }
    var typingEndedInBatch: [(conversation: ID16, account: ID16)] {
        get { scope?.typingEndedInBatch ?? [] }
        set { scope?.typingEndedInBatch = newValue }
        _modify {
            if let s = scope { yield &s.typingEndedInBatch } else { var scratch: [(conversation: ID16, account: ID16)] = []; yield &scratch }
        }
    }

    // Comment mentions (`MessagesEngine+CommentMentions`).
    /// Tests script the comments server here; nil makes the real calls.
    var commentsRemote: (any CommentMentionsRemote)?
    func setCommentsRemote(_ remote: (any CommentMentionsRemote)?) { commentsRemote = remote }
    /// Carries no account. Made on the first read.
    var commentsReader: CommentsClient?
    var commentPostsInFlight: [String: Int] {
        get { scope?.commentPostsInFlight ?? [:] }
        set { scope?.commentPostsInFlight = newValue }
        _modify {
            if let s = scope { yield &s.commentPostsInFlight } else { var scratch: [String: Int] = [:]; yield &scratch }
        }
    }
    var commentDeletesInFlight: Set<String> {
        get { scope?.commentDeletesInFlight ?? [] }
        set { scope?.commentDeletesInFlight = newValue }
        _modify {
            if let s = scope { yield &s.commentDeletesInFlight } else { var scratch: Set<String> = []; yield &scratch }
        }
    }
    var commentDeleteTasks: [String: (run: Int, task: Task<CommentDeleteOutcome, Never>)] {
        get { scope?.commentDeleteTasks ?? [:] }
        set { scope?.commentDeleteTasks = newValue }
        _modify {
            if let s = scope { yield &s.commentDeleteTasks } else { var scratch: [String: (run: Int, task: Task<CommentDeleteOutcome, Never>)] = [:]; yield &scratch }
        }
    }
    var commentDeleteRun: Int {
        get { scope?.commentDeleteRun ?? 0 }
        set { scope?.commentDeleteRun = newValue }
        _modify {
            if let s = scope { yield &s.commentDeleteRun } else { var scratch = 0; yield &scratch }
        }
    }
    /// Read by the actor before a request leaves, and inside a write's own transaction, so neither
    /// can come after a Clear began.
    let commentClearFence = CommentClearFence()
    var commentClearGeneration: Int { commentClearFence.generation }
    /// No DELETE leaves while one runs.
    var commentClearsRunning: Int { commentClearFence.running }
    /// Tests: runs after a Remove My Name was answered, before its mark is written.
    var commentRemovalBeforeWrite: (@Sendable () async -> Void)?
    func setCommentRemovalBeforeWrite(_ work: (@Sendable () async -> Void)?) { commentRemovalBeforeWrite = work }
    /// Deletes that wait for the running Clears to end before they claim their row.
    var commentClearWaiters: [CheckedContinuation<Void, Never>] = []
    /// Tests: runs after a Delete's claim committed, before its request may leave.
    var commentDeleteAfterClaim: (@Sendable () async -> Void)?
    func setCommentDeleteAfterClaim(_ work: (@Sendable () async -> Void)?) { commentDeleteAfterClaim = work }
    /// Tests: runs after pending retractions are read, before each row's request.
    var commentRetractionBeforeRequest: (@Sendable () async -> Void)?
    func setCommentRetractionBeforeRequest(_ work: (@Sendable () async -> Void)?) { commentRetractionBeforeRequest = work }
    /// Tests: holds the boot before an enrolled store opens.
    var bootHold: (@Sendable () async -> Void)?
    func setBootHold(_ hold: (@Sendable () async -> Void)?) { bootHold = hold }
    /// Tests: how many Delete taps joined one already under way.
    var commentDeleteJoins = 0
    var commentsDeletingGeneration: Int {
        get { scope?.commentsDeletingGeneration ?? 0 }
        set { scope?.commentsDeletingGeneration = newValue }
        _modify {
            if let s = scope { yield &s.commentsDeletingGeneration } else { var scratch = 0; yield &scratch }
        }
    }
    var commentsDeletingKnown: (store: MessagesStore, ids: Set<UUID>)? {
        get { scope?.commentsDeletingKnown }
        set { scope?.commentsDeletingKnown = newValue }
        _modify {
            if let s = scope { yield &s.commentsDeletingKnown } else { var scratch: (store: MessagesStore, ids: Set<UUID>)? = nil; yield &scratch }
        }
    }
    var commentsDeletingStale: Bool {
        get { scope?.commentsDeletingStale ?? false }
        set { scope?.commentsDeletingStale = newValue }
        _modify {
            if let s = scope { yield &s.commentsDeletingStale } else { var scratch = false; yield &scratch }
        }
    }
    /// Tests: reads of the pending Deletes fail while this answers true.
    var commentsDeletingReadFails: (@Sendable () async -> Bool)?
    func setCommentsDeletingReadFails(_ fails: (@Sendable () async -> Bool)?) { commentsDeletingReadFails = fails }
    /// Tests: publications begun and not yet ended.
    var commentsDeletingUnderWay = 0
    /// Tests: runs between a publication's read and its emit.
    var commentsDeletingAfterRead: (@Sendable () async -> Void)?
    func setCommentsDeletingAfterRead(_ work: (@Sendable () async -> Void)?) { commentsDeletingAfterRead = work }
    /// Tests: stands in for the upkeep's check of what is owed.
    var commentOwedCheck: (@Sendable (MessagesStore) async throws -> Bool)?
    func setCommentOwedCheck(_ check: (@Sendable (MessagesStore) async throws -> Bool)?) { commentOwedCheck = check }
    /// While something waits and Plain is online; nil never (tests run it by hand).
    var commentUpkeepEvery: TimeInterval? = FixedChoices.commentMentionUnknownAfter
    func setCommentUpkeepEvery(_ value: TimeInterval?) { commentUpkeepEvery = value }
    var commentUpkeepTask: Task<Void, Never>? {
        get { scope?.commentUpkeepTask }
        set { scope?.commentUpkeepTask = newValue }
        _modify {
            if let s = scope { yield &s.commentUpkeepTask } else { var scratch: Task<Void, Never>? = nil; yield &scratch }
        }
    }
    var commentUpkeepRun: Int {
        get { scope?.commentUpkeepRun ?? 0 }
        set { scope?.commentUpkeepRun = newValue }
        _modify {
            if let s = scope { yield &s.commentUpkeepRun } else { var scratch = 0; yield &scratch }
        }
    }
    var commentUpkeepRecheck: Bool {
        get { scope?.commentUpkeepRecheck ?? false }
        set { scope?.commentUpkeepRecheck = newValue }
        _modify {
            if let s = scope { yield &s.commentUpkeepRecheck } else { var scratch = false; yield &scratch }
        }
    }
    var commentLateTakeBackOwed: Bool {
        get { scope?.commentLateTakeBackOwed ?? false }
        set { scope?.commentLateTakeBackOwed = newValue }
        _modify {
            if let s = scope { yield &s.commentLateTakeBackOwed } else { var scratch = false; yield &scratch }
        }
    }
    var commentTakeBacksRunning: [String: Bool] {
        get { scope?.commentTakeBacksRunning ?? [:] }
        set { scope?.commentTakeBacksRunning = newValue }
        _modify {
            if let s = scope { yield &s.commentTakeBacksRunning } else { var scratch: [String: Bool] = [:]; yield &scratch }
        }
    }
    /// Tests: runs in each take-back pass once it has read the cards, before any unsend.
    var commentTakeBackAfterRead: (@Sendable () async -> Void)?
    func setCommentTakeBackAfterRead(_ work: (@Sendable () async -> Void)?) { commentTakeBackAfterRead = work }
    var commentUpkeepRunning: Bool {
        get { scope?.commentUpkeepRunning ?? false }
        set { scope?.commentUpkeepRunning = newValue }
        _modify {
            if let s = scope { yield &s.commentUpkeepRunning } else { var scratch = false; yield &scratch }
        }
    }
    /// Tests: runs between a post's answer and its cards' enqueue.
    var commentMentionBeforeEnqueue: (@Sendable () async -> Void)?
    func setCommentMentionBeforeEnqueue(_ work: (@Sendable () async -> Void)?) { commentMentionBeforeEnqueue = work }
    /// Tests: runs between a post's reservations and its request.
    var commentMentionAfterFreeze: (@Sendable () async -> Void)?
    func setCommentMentionAfterFreeze(_ work: (@Sendable () async -> Void)?) { commentMentionAfterFreeze = work }

    struct Listeners: Sendable {
        var events: [UUID: AsyncStream<MessagesBackendEvent>.Continuation] = [:]
        var quarantine: [UUID: AsyncStream<Bool>.Continuation] = [:]
        var scans: [UUID: AsyncStream<CodeScan>.Continuation] = [:]
        var accepts: [UUID: AsyncStream<String>.Continuation] = [:]
    }

    nonisolated let listeners = Mutex(Listeners())
    /// The queue moved to another position and no batch of it has begun: read inside each row's
    /// transaction (`checkQueuePosition`).
    nonisolated let queuePositionMoved = Mutex(false)
    private nonisolated let latestProfile = Mutex(MessagesProfile())

    nonisolated var publishedProfile: MessagesProfile {
        latestProfile.withLock { $0 }
    }

    deinit {
        if let observerID = serverTimeObserverID {
            config.serverTime.removeSampleObserver(observerID)
        }
        // A listener never holds the engine; the engine ends its listeners.
        let taken = listeners.withLock { state -> Listeners in
            defer { state = Listeners() }
            return state
        }
        for c in taken.events.values { c.finish() }
        for c in taken.quarantine.values { c.finish() }
        for c in taken.scans.values { c.finish() }
        for c in taken.accepts.values { c.finish() }
        for waiter in countdownSignOutCallers { waiter.resume() }
        countdownSignOutContinuation?.finish()
        try? FileManager.default.removeItem(at: scratchFolder)
    }

    private final class WeakEngineBox: Sendable {
        struct Weak: @unchecked Sendable {
            weak var engine: MessagesEngine?
        }
        let ref = Mutex(Weak())
    }

    init(_ config: MessagesEngineConfiguration) {
        self.config = config
        apiBaseURL = config.baseURL ?? config.server.apiBaseURL
        let id = UUID()
        engineID = id
        clientHeader = config.clientHeader
        let engineBox = WeakEngineBox()
        let first = AccountSession(key: SessionKey(engine: id, generation: 0))
        liveReach = Mutex(first.reach)
        let pace = LinkPace(slow: config.slowPost)
        linkPace = pace
        let uploadPace = UploadPace(slow: config.slowPost)
        self.uploadPace = uploadPace
        api = MessagesAPI(
            baseURL: config.baseURL ?? config.server.apiBaseURL,
            clientHeader: config.clientHeader,
            transport: config.transport,
            serverTime: config.serverTime,
            refusesToken: {
                let engine = engineBox.ref.withLock { $0.engine }
                guard let engine else { return true }
                return await engine.refusesAuthenticatedRequest()
            },
            onAnswer: { request in
                guard let engine = engineBox.ref.withLock({ $0.engine }) else { return }
                let reach = engine.liveReach.withLock { $0 }
                guard reach.answered(request) else { return }
                MessagesEngine.$bound.withValue(nil) {
                    LifecycleGateContext.$heldEngines.withValue([]) {
                        _ = Task { await engine.serverReturned(for: reach) }
                    }
                }
            },
            onPost: { bytes, time, wait in
                pace.posted(bytes, in: wait == nil ? nil : time)
                if let wait { uploadPace.sent(bytes, in: wait, text: time) } else { uploadPace.wasCutOff(bytes, after: time) }
            }
        )
        countdownEffectsStore = CountdownAccountEffectsStore(storeDirectory: config.directory)
        countdownIntakeJournal = config.countdownJournalDirectory.map { CountdownIntakeJournal(directory: $0) }
        current = first
        engineBox.ref.withLock { $0.engine = self }
    }

    var nowMs: UInt64 { config.now() }

    // MARK: Events

    nonisolated func events() -> AsyncStream<MessagesBackendEvent> {
        AsyncStream { continuation in
            let key = UUID()
            listeners.withLock { $0.events[key] = continuation }
            continuation.onTermination = { [weak self] _ in
                self?.listeners.withLock { $0.events[key] = nil }
            }
            MessagesEngine.$bound.withValue(nil) {
                LifecycleGateContext.$heldEngines.withValue([]) {
                    _ = Task { [weak self] in
                        await self?.publishInitialState(to: continuation)
                    }
                }
            }
        }
    }

    nonisolated func signOutQuarantinedStream() -> AsyncStream<Bool> {
        AsyncStream { continuation in
            let key = UUID()
            listeners.withLock { $0.quarantine[key] = continuation }
            continuation.onTermination = { [weak self] _ in
                self?.listeners.withLock { $0.quarantine[key] = nil }
            }
            MessagesEngine.$bound.withValue(nil) {
                LifecycleGateContext.$heldEngines.withValue([]) {
                    _ = Task { [weak self] in
                        await self?.publishInitialQuarantine(to: continuation)
                    }
                }
            }
        }
    }

    private func publishInitialQuarantine(to continuation: AsyncStream<Bool>.Continuation) async {
        await boot()
        continuation.yield(signOutQuarantined)
    }

    func emitSignOutQuarantined() {
        let value = signOutQuarantined
        let targets = listeners.withLock { $0.quarantine }
        for c in targets.values { c.yield(value) }
    }

    private func publishInitialState(to continuation: AsyncStream<MessagesBackendEvent>.Continuation) async {
        initialStatePublicationsUnderWay += 1
        defer { initialStatePublicationsUnderWay -= 1 }
        await boot()
        // While quarantined for a remembered Sign Out, a new subscriber gets only the `.loading`
        // face: no account metadata, previews or lists, and no trust snapshot.
        let published = await withSession(orElse: false) {
            // Before the account: no comment screen reads a thread without the pending Deletes.
            let deleting = await commentsDeletingForSubscriber()
            // Asked again right after a suspension, before any account-bearing event.
            guard let s = scope, s.live, !refusesAuthenticatedRequest() else { return false }
            if let deleting { continuation.yield(.commentsDeleting(deleting)) }
            // Before the account's first event, so the help log opens.
            if accountState.isReady { teamLogGate?.admit() }
            continuation.yield(.history(s.historyRetry.firstState))
            continuation.yield(.account(accountState))
            continuation.yield(.sessionAccountID(session?.accountID))
            continuation.yield(.connection(connection))
            continuation.yield(.signInMethod(session.flatMap { SignInMethod(rawValue: $0.method) }))
            let profile = currentProfile
            latestProfile.withLock { $0 = profile }
            continuation.yield(.profile(profile))
            continuation.yield(.bannedRule(session?.bannedRule))
            continuation.yield(.setupStep(setupStep))
            continuation.yield(.sessionEnd(endNotice))
            await publishAll()
            return true
        }
        if !published, signOutQuarantined {
            continuation.yield(.commentsDeleting([]))
            continuation.yield(.account(accountState))
            continuation.yield(.sessionAccountID(nil))
            continuation.yield(.connection(.offline))
            continuation.yield(.signInMethod(nil))
            latestProfile.withLock { $0 = MessagesProfile() }
            continuation.yield(.profile(MessagesProfile()))
            continuation.yield(.bannedRule(nil))
            continuation.yield(.setupStep(.publishing))
            continuation.yield(.sessionEnd(nil))
            continuation.yield(.conversations([]))
            continuation.yield(.requests([]))
            continuation.yield(.friends([]))
            continuation.yield(.blocked([]))
            continuation.yield(.unsentCount(0))
            continuation.yield(.codeFingerprint(nil))
            continuation.yield(.photos([:]))
            continuation.yield(.joinedKey(false))
            continuation.yield(.quickReactions(QuickReactions.defaults))
        }
    }

    func emit(_ event: MessagesBackendEvent) {
        guard scope != nil else { return }
        if case .profile(let value) = event {
            latestProfile.withLock { $0 = value }
        }
        #if DEBUG
        if profileEventsHeldForTest, case .profile = event { // test seam
            heldProfileEventsForTest.append(event) // test seam
            return // test seam
        } // test seam
        #endif
        let targets = listeners.withLock { $0.events }
        for c in targets.values { c.yield(event) }
        if case .account(let state) = event { noteSettingUpForExtensions(state) }
        // The pins of messages gone leave the account's at once.
        if case .messagesChanged = event {
            // One drain at a time; a change during it runs one more.
            guard !gonePinDrainScheduled else {
                gonePinDrainAgain = true
                return
            }
            gonePinDrainScheduled = true
            Task(priority: .utility) {
                repeat {
                    self.gonePinDrainAgain = false
                    await self.dropGonePins()
                } while self.gonePinDrainAgain
                self.gonePinDrainScheduled = false
            }
        }
    }

    /// Tests.
    nonisolated func listenerCountsForTest() -> (events: Int, scans: Int, accepts: Int) {
        listeners.withLock { (events: $0.events.count, scans: $0.scans.count, accepts: $0.accepts.count) }
    }

    var accountState: MessagesAccountState {
        guard booted else { return .loading }
        if updateRequired { return .updateRequired }
        if sessionFileUnreadable || pendingDeletesUnreadable || pendingFolderEraseUnreadable
            || localFilesUnreadable || pendingSignOutsUnreadable || pendingSignOutIntentUnreadable
            || signOutQuarantined
        {
            return .loading
        }
        guard let session else { return .signedOut }
        if cachedPendingFolderErase { return .signedOut }
        if let account = ID16(uuidString: session.accountID),
           let pendingDelete = cachedPendingDeletes[account],
           !(pendingDelete.scope == .accountOnly && pendingDelete.localErased)
        {
            return .signedOut
        }
        if session.banned { return .banned }
        if session.invalid { return .signInAgain }
        let account = MessagesAccount(
            id: session.accountID, handle: session.handle, memberNumber: session.memberNumber,
            createdAt: Date(timeIntervalSince1970: Double(session.createdAtMs) / 1000)
        )
        if token == nil { return sessionItemUnreadable ? .settingUp(account) : .signInAgain }
        if session.handle == nil { return .needsHandle(account) }
        return session.enrolled && store != nil ? .ready(account) : .settingUp(account)
    }

    func emitAccount() {
        emitSignOutQuarantined()
        if signOutQuarantined {
            emit(.sessionEnd(nil))
            emit(.account(accountState))
            emit(.signInMethod(nil))
            emit(.bannedRule(nil))
            emit(.sessionAccountID(nil))
            return
        }
        if accountState.isReady { teamLogGate?.admit() }
        emit(.sessionEnd(endNotice))
        // First, so an account is never ready with its history taken for read.
        emitHistoryState()
        emit(.account(accountState))
        emit(.signInMethod(session.flatMap { SignInMethod(rawValue: $0.method) }))
        emit(.bannedRule(session?.bannedRule))
        emit(.sessionAccountID(session?.accountID))
        // The extensions learn of a session that ended or a ban (and its lifting) as Plain does.
        updateSessionFileEnded()
    }

    func setConnection(_ value: MessagesConnection) {
        guard scope != nil else { return }
        guard connection != value else { return }
        connection = value
        emit(.connection(value))
        // Without the stream a "stopped" would be missed: no bubble outlives it.
        if value != .connected { clearTypingIn() } else { forgetSlowTyping() }
    }

    // MARK: Session file and boot

    var sessionURL: URL? { config.directory?.appending(path: "session.json") }
    /// When there is no folder (tests).
    private var memorySession: Data?

    /// Never deletes. False when retired or when the write failed: a caller that must not go on
    /// before the session is on disk (a session's end, before its token goes) checks it.
    @discardableResult
    func saveSession() -> Bool {
        guard let s = scope else { return false }
        guard let session = s.stored else { return true }
        if let left = sessionFileWritesLeft {
            if left == 0 { sessionFileWriteFails = true }
            sessionFileWritesLeft = left == 0 ? nil : left - 1
        }
        if sessionFileWriteFails {
            s.blocksOwedSaved = false
            return false
        }
        guard let data = try? JSONEncoder().encode(session) else { return false }
        memorySession = data
        guard let sessionURL, let directory = config.directory else { return true }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do { try data.write(to: sessionURL, options: [.atomic]) } catch {
            s.blocksOwedSaved = false
            return false
        }
        s.blocksOwedSaved = true
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: sessionURL.path
        )
        #endif
        return true
    }

    /// Only when `current.key == expected`. Attempts removal directly, and is true only once the
    /// file is verified absent.
    @discardableResult
    func removeSessionFile(expected: SessionKey) -> Bool {
        guard current.key == expected else { return false }
        if let sessionURL {
            if sessionFileRemoveFails {
                switch FileRead.stat(at: sessionURL) {
                case .absent:
                    memorySession = nil
                    return true
                case .present, .unreadable:
                    return false
                }
            }
            do {
                try FileRead.removeIfPresent(at: sessionURL)
            } catch {
                return false
            }
            guard case .absent = FileRead.stat(at: sessionURL) else { return false }
            memorySession = nil
            return true
        }
        if memorySession != nil, sessionFileRemoveFails { return false }
        memorySession = nil
        return true
    }

    /// `PlainTeam`: the help chat's log on this phone goes with the account.
    static let storeFileNames = ["messages.sqlite", "messages.sqlite-wal", "messages.sqlite-shm", "Attachments", "PlainTeam"]

    enum SessionFileRead: Equatable {
        case absent
        case loaded(StoredSession)
        case unreadable
    }

    static func isNoSuchFile(_ error: any Error) -> Bool {
        FileRead.isNoSuchFile(error)
    }

    /// `.absent` only when the file verifiably does not exist: unreadable ownership evidence is
    /// never treated as ownerless local files.
    func readSessionFile() -> SessionFileRead {
        if sessionFileReadFailuresRemaining > 0 {
            sessionFileReadFailuresRemaining -= 1
            return .unreadable
        }
        guard let sessionURL else {
            guard let memorySession else { return .absent }
            guard let decoded = try? JSONDecoder().decode(StoredSession.self, from: memorySession),
                  ID16(uuidString: decoded.accountID) != nil
            else {
                return .unreadable
            }
            return .loaded(decoded)
        }
        switch FileRead.read(at: sessionURL, decode: { data -> StoredSession in
            let decoded = try JSONDecoder().decode(StoredSession.self, from: data)
            guard ID16(uuidString: decoded.accountID) != nil else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return decoded
        }) {
        case .absent:
            return .absent
        case .present(let decoded):
            return .loaded(decoded)
        case .unreadable:
            return .unreadable
        }
    }

    /// So `AccountLifecycle` verifies that the whole folder is absent and fails closed on
    /// unreadable paths.
    func localFilesState(sessionFileRead: SessionFileRead? = nil) -> AccountLifecycle.LocalFiles {
        let read = sessionFileRead ?? readSessionFile()
        let sessionFilePresent: Bool
        let sessionFileAccount: ID16?
        switch read {
        case .absent:
            sessionFilePresent = false
            sessionFileAccount = nil
        case .loaded(let stored):
            sessionFilePresent = true
            sessionFileAccount = ID16(uuidString: stored.accountID)
        case .unreadable:
            // Unreadable or undecodable is never verified absent.
            sessionFilePresent = true
            sessionFileAccount = nil
        }
        var storeFilesPresent = false
        var storeFilesUnreadable = false
        if let directory = config.directory {
            for name in Self.storeFileNames {
                switch FileRead.stat(at: directory.appending(path: name)) {
                case .present:
                    storeFilesPresent = true
                case .absent:
                    break
                case .unreadable:
                    storeFilesUnreadable = true
                }
            }
        }
        var profilePhotoPresent = false
        var profilePhotoUnreadable = false
        if let photoURL = ownPhotoURL {
            switch FileRead.stat(at: photoURL) {
            case .present:
                profilePhotoPresent = true
            case .absent:
                break
            case .unreadable:
                profilePhotoUnreadable = true
            }
        }
        return AccountLifecycle.LocalFiles(
            sessionFilePresent: sessionFilePresent,
            sessionFileAccount: sessionFileAccount,
            storeFilesPresent: storeFilesPresent,
            profilePhotoPresent: profilePhotoPresent,
            storeFilesUnreadable: storeFilesUnreadable,
            profilePhotoUnreadable: profilePhotoUnreadable
        )
    }

    /// No network, and no database unless signed in and enrolled. Runs once, on the first
    /// subscriber (never at launch: the service is made after the first frame).
    func boot() async {
        // Only after boot has COMPLETED, never while `bootOnce()` is still in progress.
        guard !bootCompleted else { return }
        // A second caller waits for the boot in progress: a background launch's first call may be a
        // notification's reply or a send.
        if bootTask == nil {
            bootTask = MessagesEngine.$bound.withValue(nil) {
                LifecycleGateContext.$heldEngines.withValue([]) {
                    Task { await self.bootOnce() }
                }
            }
        }
        await bootTask?.value
    }

    private func bootOnce() async {
        guard !booted else {
            bootCompleted = true
            return
        }
        booted = true
        defer { bootCompleted = true }
        if let directory = config.directory {
            let scratch = directory.appending(path: "scratch")
            for name in (try? FileManager.default.contentsOfDirectory(atPath: scratch.path)) ?? [] where name.hasPrefix("staging-") {
                try? FileManager.default.removeItem(at: scratch.appending(path: name))
            }
        }
        var needsPendingDeletesRecovery = false
        switch ledgerRecoveryMarkerState(.pendingDeletes) {
        case .present:
            cachedPendingDeletes = [:]
            pendingDeletesUnreadable = true
            needsPendingDeletesRecovery = true
        case .unreadable:
            cachedPendingDeletes = [:]
            pendingDeletesUnreadable = true
        case .absent:
            do {
                cachedPendingDeletes = try readPendingDeletes()
                pendingDeletesUnreadable = false
            } catch LedgerParseError.damaged {
                cachedPendingDeletes = [:]
                pendingDeletesUnreadable = true
                if recordDeterministicLedgerDamage(.pendingDeletes) >= FixedChoices.damagedLedgerRecoveryAttempts {
                    needsPendingDeletesRecovery = true
                }
            } catch {
                cachedPendingDeletes = [:]
                pendingDeletesUnreadable = true
            }
        }
        var needsForgetJoinedKeyRecovery = false
        if config.directory != nil {
            switch ledgerRecoveryMarkerState(.forgetJoinedKey) {
            case .present:
                needsForgetJoinedKeyRecovery = true
            case .unreadable:
                break
            case .absent:
                do {
                    _ = try joinedKeysToForget()
                } catch LedgerParseError.damaged {
                    if recordDeterministicLedgerDamage(.forgetJoinedKey) >= FixedChoices.damagedLedgerRecoveryAttempts {
                        needsForgetJoinedKeyRecovery = true
                    }
                } catch {}
            }
        }
        do {
            cachedPendingFolderErase = try readPendingFolderErase()
            pendingFolderEraseUnreadable = false
        } catch {
            cachedPendingFolderErase = false
            pendingFolderEraseUnreadable = true
        }
        switch readPendingSignOutIntentLoad() {
        case .present(let intent):
            cachedPendingSignOutIntent = intent
            pendingSignOutIntentUnreadable = false
        case .absent:
            cachedPendingSignOutIntent = nil
            pendingSignOutIntentUnreadable = false
        case .legacyUnowned:
            // A marker of the single byte 1 has no owner: remove it with no other action, never
            // binding it to the current session.
            cachedPendingSignOutIntent = nil
            pendingSignOutIntentUnreadable = false
            _ = clearPendingSignOutIntent()
        case .unreadable:
            cachedPendingSignOutIntent = nil
            pendingSignOutIntentUnreadable = true
        }
        switch readSessionFile() {
        case .loaded(let stored):
            current.stored = stored
            sessionFileUnreadable = false
        case .absent:
            current.stored = nil
            sessionFileUnreadable = false
            // Messages files with a verified absent session file are an owed folder erase, so
            // adoption and store open verify clearance. If the presence checks fail, the state
            // stays unknown.
            let files = localFilesState(sessionFileRead: .absent)
            if files.anyUnreadable {
                localFilesUnreadable = true
            } else {
                localFilesUnreadable = false
                if files.anyPresent {
                    cachedPendingFolderErase = true
                }
            }
        case .unreadable:
            // Unknown ownership: never plan an erase; store open and adoption stay blocked while
            // `reconcileSessionItem()` retries.
            current.stored = nil
            sessionFileUnreadable = true
        }
        if sessionFileUnreadable { await recoverDamagedSession() } else { resetLedgerDamageCount(.session) }
        if pendingSignOutIntentUnreadable { recoverDamagedSignOutIntent() } else { resetLedgerDamageCount(.signOutIntent) }
        if needsPendingDeletesRecovery {
            await recoverDamagedPendingDeletes()
        }
        if needsForgetJoinedKeyRecovery {
            await recoverDamagedForgetJoinedKey()
        }
        let pendingDelete = current.stored.flatMap { ID16(uuidString: $0.accountID) }.map {
            if let record = cachedPendingDeletes[$0] { return !(record.scope == .accountOnly && record.localErased) }
            return false
        } ?? false
        endNotice = (
            pendingDelete || cachedPendingFolderErase || sessionFileUnreadable
                || pendingDeletesUnreadable || pendingFolderEraseUnreadable || localFilesUnreadable
                || pendingSignOutIntentUnreadable || signOutQuarantined
        ) ? nil : current.stored?.ended
        if signOutQuarantined {
            applySignOutQuarantine(for: current.key)
        }
        if let hook = bootBeforeStoreOpenHookForTest { await hook() }
        await reconcileSessionItem(duringBoot: true)
    }

    /// Reconciles `session.json` (when previously unreadable) and Keychain `.session` with the
    /// loaded session. A read failure leaves `token` nil and marks what was unreadable, without
    /// marking `session.invalid`, planning an erase, or dropping the join checkpoint; a later
    /// successful read runs the same checks as boot (pending sign-out, invalid-session recovery,
    /// store open).
    func reconcileSessionItem(duringBoot: Bool = false, finishPendingSignOut: Bool = false) async {
        if let running = reconcileTask {
            await running.value
        }
        if !duringBoot, !hasUnresolvedSignOutState,
           pendingSignOutIntentClearOwed || (cachedPendingSignOutIntent != nil && !pendingSignOutIntentMatchesCurrent)
        {
            _ = clearPendingSignOutIntent()
            return
        }
        guard duringBoot || sessionFileUnreadable || sessionItemUnreadable || deviceKeyUnreadable
            || storeOpenUnreadable || pendingDeletesUnreadable || pendingFolderEraseUnreadable
            || localFilesUnreadable || pendingSignOutsUnreadable || pendingSignOutIntentUnreadable
            || sharedSignOutInvalidation != nil
            || (finishPendingSignOut && signOutQuarantined && pendingSignOutIntentTask == nil)
        else { return }
        let task = MessagesEngine.$bound.withValue(nil) {
            LifecycleGateContext.$heldEngines.withValue([]) {
                Task { await self.performReconcileSessionItem(duringBoot: duringBoot) }
            }
        }
        reconcileTask = task
        await task.value
        if reconcileTask == task { reconcileTask = nil }
        if sharedSignOutInvalidation != nil, current.stored == nil || signOutQuarantined {
            retrySharedSignOutInvalidation()
        }
        if finishPendingSignOut, signOutQuarantined, pendingSignOutIntentTask == nil, !hasUnresolvedSignOutPreStoreState, current.stored != nil {
            await finishPendingSignOutIntent()
        }
    }

    private func performReconcileSessionItem(duringBoot: Bool) async {
        let wasUnreadable = sessionFileUnreadable || sessionItemUnreadable || deviceKeyUnreadable
            || storeOpenUnreadable || pendingDeletesUnreadable || pendingFolderEraseUnreadable
            || localFilesUnreadable || pendingSignOutsUnreadable || pendingSignOutIntentUnreadable
        let startKey = current.key
        if sessionFileUnreadable {
            guard !duringBoot else { return }
            switch readSessionFile() {
            case .unreadable:
                return
            case .absent:
                sessionFileUnreadable = false
                current.stored = nil
                let files = localFilesState(sessionFileRead: .absent)
                if files.anyUnreadable {
                    localFilesUnreadable = true
                    return
                }
                localFilesUnreadable = false
                if files.anyPresent {
                    cachedPendingFolderErase = true
                }
            case .loaded(let stored):
                sessionFileUnreadable = false
                current.stored = stored
                let pendingDelete = ID16(uuidString: stored.accountID).map {
                    if let record = cachedPendingDeletes[$0] { return !(record.scope == .accountOnly && record.localErased) }
                    return false
                } ?? false
                endNotice = (pendingDelete || cachedPendingFolderErase || pendingDeletesUnreadable || pendingFolderEraseUnreadable || localFilesUnreadable) ? nil : stored.ended
            }
        }
        if pendingDeletesUnreadable {
            guard !duringBoot else { return }
            do {
                cachedPendingDeletes = try readPendingDeletes()
                pendingDeletesUnreadable = false
            } catch {
                return
            }
        }
        if pendingFolderEraseUnreadable {
            guard !duringBoot else { return }
            do {
                let markerPresent = try readPendingFolderErase()
                pendingFolderEraseUnreadable = false
                if current.stored == nil, !sessionFileUnreadable {
                    let files = localFilesState(sessionFileRead: .absent)
                    if files.anyUnreadable {
                        localFilesUnreadable = true
                        cachedPendingFolderErase = markerPresent
                        return
                    }
                    localFilesUnreadable = false
                    cachedPendingFolderErase = markerPresent || files.anyPresent
                } else {
                    cachedPendingFolderErase = markerPresent
                }
            } catch {
                return
            }
        }
        if localFilesUnreadable {
            guard !duringBoot else { return }
            let files = localFilesState(sessionFileRead: current.stored == nil ? .absent : nil)
            if files.anyUnreadable {
                return
            }
            localFilesUnreadable = false
            if current.stored == nil, !sessionFileUnreadable, files.anyPresent {
                cachedPendingFolderErase = true
            }
        }
        if pendingSignOutIntentUnreadable {
            guard !duringBoot else { return }
            switch readPendingSignOutIntentLoad() {
            case .present(let intent):
                cachedPendingSignOutIntent = intent
                pendingSignOutIntentUnreadable = false
            case .absent:
                cachedPendingSignOutIntent = nil
                pendingSignOutIntentUnreadable = false
            case .legacyUnowned:
                cachedPendingSignOutIntent = nil
                pendingSignOutIntentUnreadable = false
                _ = clearPendingSignOutIntent()
            case .unreadable:
                return
            }
        }
        if wasUnreadable, let stored = current.stored {
            let pendingDelete = ID16(uuidString: stored.accountID).map {
                if let record = cachedPendingDeletes[$0] { return !(record.scope == .accountOnly && record.localErased) }
                return false
            } ?? false
            endNotice = (pendingDelete || cachedPendingFolderErase || signOutQuarantined) ? nil : stored.ended
        }
        // Whatever the session is now: an enrolled one would meet it when it opens its store, any
        // other never.
        await finishStoreReset()
        guard current.key == startKey, current.live else { return }
        // Noted by a sign-out the app stopped in, or one that met a locked phone.
        forgetNotedJoinedKeys()
        // One whose account is a pending deletion, or whose folder erase is still owed, is never
        // treated as live or "Sign in again".
        let sessionAwaitsDeleteErase = current.stored.flatMap { ID16(uuidString: $0.accountID) }.map {
            if let record = cachedPendingDeletes[$0] { return !(record.scope == .accountOnly && record.localErased) }
            return false
        } ?? false
        if cachedPendingFolderErase || sessionAwaitsDeleteErase {
            sessionItemUnreadable = false
            deviceKeyUnreadable = false
            storeOpenUnreadable = false
            pendingSignOutsUnreadable = false
            if pendingSignOutIntentClearOwed
                || (cachedPendingSignOutIntent != nil && !pendingSignOutIntentMatchesCurrent)
            {
                _ = clearPendingSignOutIntent()
            }
            do { try Self.$bound.withValue(current.key) { try sweepTokens() } } catch { Self.logFailure("messages.resetProof", error) }
            if wasUnreadable, current.key == startKey, current.live {
                Self.$bound.withValue(current.key) { emitAccount() }
            }
            _ = await sweepOrphanCountdownJournalBuckets(
                expectedIdentity: .signedOut,
                expectedSessionEpoch: currentBatchEpoch
            )
            return
        }
        // Only a token that is surely gone says the session is over, never a failed read.
        let read = Result { try config.secrets.readThreeWay(.session).valueOrAbsent() }
        switch read {
        case .failure:
            if current.stored != nil { sessionItemUnreadable = true }
        case .success:
            sessionItemUnreadable = false
        }
        // Whatever an older build left where the steps below may destroy it is in the vault first.
        // A failure is tried again by each of those steps, which destroy nothing without it.
        do { try Self.$bound.withValue(current.key) { try sweepTokens() } } catch { Self.logFailure("messages.resetProof", error) }
        guard current.stored != nil else {
            deviceKeyUnreadable = false
            storeOpenUnreadable = false
            pendingSignOutsUnreadable = false
            if duringBoot {
                sweepOrphanLeftoversAtBoot(sessionItemRead: read)
            }
            if cachedPendingSignOutIntent != nil || pendingSignOutIntentClearOwed {
                _ = clearPendingSignOutIntent()
            }
            if sharedSignOutInvalidation != nil {
                retrySharedSignOutInvalidation()
            }
            if wasUnreadable, current.key == startKey, current.live {
                Self.$bound.withValue(current.key) { emitAccount() }
            }
            _ = await sweepOrphanCountdownJournalBuckets(
                expectedIdentity: .signedOut,
                expectedSessionEpoch: currentBatchEpoch
            )
            return
        }
        switch read {
        case .failure:
            // Standing is unknown, not ended: `token` stays nil without marking `session.invalid`
            // or dropping the join checkpoint.
            sessionItemUnreadable = true
            if signOutQuarantined {
                applySignOutQuarantine(for: current.key)
                return
            }
            if current.stored?.enrolled != true, current.stored?.keyAsked == true { current.setupStep = .keyMissing }
            return
        case .success(let raw):
            let signingOut: Bool
            if let id = raw.flatMap(PendingSignOuts.id(of:)) {
                let listedResult = Result { try readPendingSignOutIDs() }
                let itemsRead = config.secrets.readSignOutTokenIDsThreeWay()
                if duringBoot, case .success(let listed) = listedResult {
                    sweepOrphanLeftoversAtBoot(
                        sessionItemRead: read,
                        listed: listed,
                        pendingItemsRead: itemsRead
                    )
                }
                let listedMatch = (try? listedResult.get())?.contains(id) == true
                let itemsMatch: Bool
                if case .present(let ids) = itemsRead {
                    itemsMatch = ids.contains(id)
                } else {
                    itemsMatch = false
                }
                if listedMatch || itemsMatch {
                    pendingSignOutsUnreadable = false
                    signingOut = true
                } else if case .failure = listedResult {
                    pendingSignOutsUnreadable = true
                    if signOutQuarantined { applySignOutQuarantine(for: current.key) }
                    return
                } else if case .unreadable = itemsRead {
                    pendingSignOutsUnreadable = true
                    if signOutQuarantined { applySignOutQuarantine(for: current.key) }
                    return
                } else {
                    pendingSignOutsUnreadable = false
                    signingOut = false
                }
            } else if pendingSignOutsUnreadable {
                let listedOK = (try? readPendingSignOutIDs()) != nil
                let itemsOK: Bool
                switch config.secrets.readSignOutTokenIDsThreeWay() {
                case .present, .absent:
                    itemsOK = true
                case .unreadable:
                    itemsOK = false
                }
                guard listedOK && itemsOK else {
                    pendingSignOutsUnreadable = true
                    if signOutQuarantined { applySignOutQuarantine(for: current.key) }
                    return
                }
                pendingSignOutsUnreadable = false
                signingOut = false
            } else {
                pendingSignOutsUnreadable = false
                signingOut = false
                if duringBoot {
                    sweepOrphanLeftoversAtBoot(sessionItemRead: read)
                }
            }
            // A Sign Out keeps its token as pending before it erases anything: a session whose
            // token is pending was being signed out when the app stopped, so the erase finishes
            // now.
            if signingOut {
                // An erase the vault cannot back yet erases nothing: the session counts as ended,
                // so its token is never used again, and the next start, sign-in or Sign Out
                // finishes.
                let erased = await runLocalLifecycleWithAsyncLockRetry(.signOut)
                if !erased || current.stored != nil {
                    current.stored?.invalid = true
                    Self.$bound.withValue(current.key) { saveSession() }
                } else {
                    _ = await sweepOrphanCountdownJournalBuckets(
                        expectedIdentity: .signedOut,
                        expectedSessionEpoch: currentBatchEpoch
                    )
                }
                return
            }
            // An ended session's token is never used again (a reset proof may still sit there).
            current.token = current.stored?.invalid == true ? nil : raw.map { Base64URL.encode($0) }
            if current.token == nil {
                // The token is gone though nothing marked the session's end: its scan's checkpoint
                // goes with it, so a key a scan brought never serves a later sign-in on its word.
                if raw == nil, current.stored?.invalid != true {
                    if let checkpointKey = Self.$bound.withValue(current.key, operation: { currentJoinCheckpointKey() }) {
                        current.stored?.joinRevoked = checkpointKey
                    }
                    current.stored?.dropJoinCheckpoint()
                    current.stored?.invalid = true
                    Self.$bound.withValue(current.key) { saveSession() }
                }
                current.stored?.invalid = true
            }
            // A stale Sign Out intent of another account or a retired session goes, with no other
            // action on the current session.
            if pendingSignOutIntentClearOwed
                || (cachedPendingSignOutIntent != nil && !pendingSignOutIntentMatchesCurrent)
            {
                _ = clearPendingSignOutIntent()
            }
            // Quarantined for a remembered Sign Out: invalidate extension access and clear
            // subscriber state at once, and do NOT open the store or publish signed-in state; only
            // foreground activation's retry opens the store, under `signOutRetry`.
            if signOutQuarantined {
                applySignOutQuarantine(for: current.key)
                return
            }
            // The ask was on screen when Plain last ran: it is there again at once.
            if current.stored?.enrolled != true, current.stored?.keyAsked == true { current.setupStep = .keyMissing }
            if current.stored?.enrolled == true, current.store == nil {
                if duringBoot, let bootHold { await bootHold() }
                if current.key == startKey, current.live, current.stored?.enrolled == true, current.store == nil {
                    await openEnrolledStore()
                    if current.key == startKey, current.live {
                        await Self.$bound.withValue(current.key) {
                            await dropIdleCommentMentions()
                        }
                    }
                }
            }
            if wasUnreadable, !signOutQuarantined, current.key == startKey, current.live {
                await Self.$bound.withValue(current.key) {
                    emitProfile()
                    emitAccount()
                    await publishAll()
                }
            }
        }
        let bootIdentity = currentCountdownAccountIdentity(ensureSecret: false)
        let bootEpoch = currentBatchEpoch
        _ = await sweepOrphanCountdownJournalBuckets(
            expectedIdentity: bootIdentity,
            expectedSessionEpoch: bootEpoch
        )
    }

    /// Opens the store and checks that it belongs to the keys in the Keychain (storage S11 "At
    /// every open"). A store without its keys cannot be used: the device enrolls again as a new
    /// device.
    func openEnrolledStore() async {
        let bootKey = current.key
        guard current.store == nil else { return }
        guard let stored = current.stored, let account = ID16(uuidString: stored.accountID),
              let device = stored.deviceID.flatMap(ID16.init(uuidString:))
        else {
            deviceKeyUnreadable = false
            storeOpenUnreadable = false
            current.stored?.enrolled = false
            return
        }
        let key: DeviceKey?
        do {
            key = try config.secrets.deviceKey()
            deviceKeyUnreadable = false
        } catch {
            // Unknown, not missing: do not re-enroll; retry on the next start or activation.
            Self.logFailure("messages.deviceKey", error)
            deviceKeyUnreadable = true
            return
        }
        guard let key else {
            storeOpenUnreadable = false
            current.stored?.enrolled = false
            return
        }
        switch await openStoreOrRecover({ try openStore(expectedAccount: account) }) {
        case .opened(let raw, let row):
            if current.store != nil {
                current.provisionalStores.removeAll { $0 === raw }
                raw.close()
                return
            }
            if let existingAccount = row?.accountID, existingAccount != account.uuidString {
                Self.log.error("store belongs to another account; refusing open")
                current.provisionalStores.removeAll { $0 === raw }
                raw.close()
                storeOpenUnreadable = false
                current.stored?.enrolled = false
                return
            }
            guard row?.keyHash == Crypto.sha256(key.publicKey.raw).raw else {
                Self.log.error("store does not match the device key; enrolling again")
                await rejectMismatchedStore(expected: bootKey)
                return
            }
            current.provisionalStores.removeAll { $0 === raw }
            storeOpenUnreadable = false
            Self.$bound.withValue(bootKey) {
                self.store = SessionStore(base: raw)
                deviceKey = key
                own = OwnIdentity(account: account, device: device, handle: stored.handle)
                if !signOutQuarantined {
                    writeSessionFile(signedIn: true)
                }
            }
            if !signOutQuarantined {
                // Made for every enrolled install, whatever the Live Activities setting, so
                // notification decoration always has a tag once unlocked.
                let tag = CountdownAccountTag.make(account: account, ensuringIn: config.secrets)
                await Self.$bound.withValue(bootKey) {
                    await refreshCountdownWorkLive(in: raw, account: account, accountTag: tag)
                    guard current.key == bootKey, current.live, current.store?.base === raw else { return }
                    if countdownWorkLive, let tag, !tag.isEmpty {
                        _ = try? await CountdownActionStore.adoptLegacyActions(to: tag, in: raw)
                        guard current.key == bootKey, current.live, current.store?.base === raw else { return }
                        needsCountdownInFlightReset = true
                        _ = await attemptCountdownInFlightReset(
                            resetBackoff: true,
                            scheduleRetryOnFailure: true,
                            wakeOutboxOnSuccess: false
                        )
                        guard current.key == bootKey, current.live, current.store?.base === raw else { return }
                        if let sampledNow = sampledServerNowMs {
                            _ = await runCountdownRetentionMaintenance(for: tag, sampledNowMs: sampledNow)
                        }
                    }
                }
            }
        case .reset, .retired:
            break
        case .failed(let error):
            Self.logFailure("messages.storeOpen", error)
            if current.key == bootKey, current.live {
                if let messagesError = error as? MessagesError, messagesError == .server(code: "store_account_mismatch") {
                    storeOpenUnreadable = false
                    current.stored?.enrolled = false
                } else {
                    storeOpenUnreadable = true
                }
            }
        }
    }

    /// Closes provisional stores, removes the mismatched store files and marks the session
    /// unenrolled. Only when `current.key == expected` and live.
    func rejectMismatchedStore(expected: SessionKey) async {
        await withLifecycleGateSync {
            guard current.key == expected, current.live else { return }
            let provisional = current.provisionalStores
            current.provisionalStores = []
            for opened in provisional { opened.close() }
            _ = removeStoreFiles(expected: expected)
            do { try removeStoreRecoveryFiles() } catch { Self.logFailure("messages.storeReset", error) }
            storeOpenUnreadable = false
            current.stored?.enrolled = false
            Self.$bound.withValue(expected) { saveSession() }
        }
    }

    func openStore(expectedAccount: ID16? = nil) throws -> MessagesStore {
        // No store opens in this folder while an account's local erase is still owed.
        if hasPendingFolderErase() {
            throw MessagesError.server(code: "keychain")
        }
        if storeOpenFailuresRemaining > 0 {
            storeOpenFailuresRemaining -= 1
            throw CocoaError(.fileReadUnknown)
        }
        let opened: MessagesStore
        if let directory = config.directory {
            opened = try MessagesStore.open(directory: directory)
        } else {
            opened = try MessagesStore.inMemory()
        }
        // Reject a database whose `account` row belongs to another account.
        if let expected = expectedAccount ?? current.stored.flatMap({ ID16(uuidString: $0.accountID) }) {
            let existing: String?
            do {
                existing = try opened.storedAccountID()
            } catch {
                opened.close()
                throw error
            }
            if let existing, existing != expected.uuidString {
                opened.close()
                throw MessagesError.server(code: "store_account_mismatch")
            }
        }
        return opened
    }

    /// Open or not; fails closed (`true`) when unreadable.
    func storeFilesExist() -> Bool {
        guard let directory = config.directory else { return false }
        switch FileRead.stat(at: directory.appending(path: "messages.sqlite")) {
        case .absent: return false
        case .present, .unreadable: return true
        }
    }

    @discardableResult
    func removeStoreFiles(expected: SessionKey) -> Bool {
        guard current.key == expected else { return false }
        // The help log's gate closes first: an open under way never makes the folder again.
        teamLogGate?.leave(close: true)
        #if DEBUG
        beforeRemoveStoreFiles?()
        #endif
        guard let directory = config.directory else { return true }
        let urls = Self.storeFileNames.map { directory.appending(path: $0) }
        if storeFileRemoveFails {
            return urls.allSatisfy {
                if case .absent = FileRead.stat(at: $0) { true } else { false }
            }
        }
        for url in urls {
            do {
                try FileRead.removeIfPresent(at: url)
            } catch {
                return false
            }
        }
        return urls.allSatisfy {
            if case .absent = FileRead.stat(at: $0) { true } else { false }
        }
    }

    // MARK: Lifecycle

    func setActive(_ value: Bool) async {
        let wasBooted = booted
        await boot()
        active = value
        if value {
            scope?.picturesWait = false
            // History stopped by a busy spell runs again; the connect's catch-up reads it.
            scope?.historyRetry.resumeInForeground()
            scope?.historyReadLimit.reset()
            if wasBooted || hasUnresolvedSignOutState || cachedPendingSignOutIntent != nil
                || pendingSignOutIntentClearOwed || sharedSignOutInvalidation != nil
            {
                await reconcileSessionItem(finishPendingSignOut: true)
            }
            if sharedSignOutInvalidation != nil, current.stored == nil || signOutQuarantined {
                retrySharedSignOutInvalidation()
            }
            // In order, so the pending retry and the status checks never race on the same token
            // (auth §7.8).
            if !signOutQuarantined {
                MessagesEngine.$bound.withValue(nil) {
                    LifecycleGateContext.$heldEngines.withValue([]) {
                        _ = Task {
                            await self.retryPendingSignOut()
                            await self.checkEndedAccount()
                        }
                    }
                }
            }
            await withSession(orElse: ()) {
                if session?.banned == true, token != nil {
                    Task { _ = try? await self.banRule() }
                    // Messages does not connect while banned, so the connect's upkeep never runs:
                    // each activation runs it here, and it arms its own next run while a Delete is
                    // still pending.
                    Task { await self.commentMentionsUpkeep() }
                }
                // The Share extension heard the server refuse the session: Plain asks it too.
                Task { await self.checkSessionEndMark() }
                // The Share sheet lists from the extensions' copy while Plain is in the background,
                // so it is written at each return to Plain.
                Task { await self.writeTrustSnapshotIfNeeded(force: true) }
                // A batch at a time while Plain is in front: a chat's first Links tab then has
                // little left to read.
                Task(priority: .background) { await self.findGalleryLinksInBackground() }
                // Where packages were mentioned, the same way.
                Task(priority: .background) { await self.findPackageMentionsInBackground() }
                Task(priority: .background) { await self.dropGonePins() }
                await resume()
                await serverMayBeBack()
                // What came meanwhile is read in the conversation on screen, and its signal runs
                // again. One may leave, or Plain go again, while another is read.
                for visible in visibleConversations where active && visibleConversations.contains(visible) {
                    await markRead(conversationID: visible.uuidString)
                }
                startVisibleSignal()
                // What iOS cut short while Plain was away goes on now, not at the ladder's next
                // step.
                kickTransfers()
                askForAwaitedPhotos()
                await syncOpenChatLoads()
            }
        } else {
            timesLeft += 1
            let left = timesLeft
            // Before anything suspends: a quick return to the front starts its own.
            scope?.pathTask?.cancel()
            scope?.pathTask = nil
            pagePace.forget()
            endQueueHolds()
            endWaitsBehindFront()
            // Each activation syncs the settings anyway.
            scope?.stopSettingsRetry()
            scope?.settingsRetries = (0, 0)
            await withSession(orElse: ()) {
                await syncOpenChatLoads()
                // Before the stream goes: "stopped" to whoever sees this account typing.
                await stopAllTyping()
            }
            // In front again meanwhile: the stream and the waits go on. A later leaving ends them.
            // Looked at anew after each `await`.
            guard !active, timesLeft == left else { return }
            disarmServerTimeObserverForOutbox()
            cancelCountdownInFlightResetRetry(clearObligation: false)
            cancelCountdownHoldRetry(resetAttempts: false)
            await withSession(orElse: ()) {
                guard !active, timesLeft == left else { return }
                streamTask?.cancel()
                streamTask = nil
                if scope?.collectsInFront == true { scope?.collecting?.cancel() }
                scope?.waitingPass?.cancel()
                scope?.waitingPass = nil
                visibleTask?.cancel()
                visibleTask = nil
                scope?.friendTimer?.cancel()
                scope?.friendTimer = nil
                setConnection(.offline)
                // Nothing waits in the background: card pictures wait for the next connect.
                pauseCardImageRetries()
            }
        }
    }

    var hasUnreadableBootState: Bool {
        sessionFileUnreadable || deviceKeyUnreadable || storeOpenUnreadable
            || pendingDeletesUnreadable || pendingFolderEraseUnreadable || localFilesUnreadable
            || pendingSignOutsUnreadable || pendingSignOutIntentUnreadable
    }

    /// Excludes `deviceKeyUnreadable` and `storeOpenUnreadable`, so the foreground Sign Out retry
    /// can try `openEnrolledStore()` again before the full predicate is evaluated.
    var hasUnresolvedSignOutPreStoreState: Bool {
        sessionFileUnreadable || sessionItemUnreadable || pendingDeletesUnreadable
            || pendingFolderEraseUnreadable || localFilesUnreadable
            || pendingSignOutsUnreadable || pendingSignOutIntentUnreadable
    }

    /// Boot ownership or the pending sign-outs are not known yet: an explicit Sign Out must defer
    /// rather than proceed with `held == nil` or skip leftovers.
    var hasUnresolvedSignOutState: Bool {
        hasUnreadableBootState || sessionItemUnreadable
    }

    /// Continues whatever the account's state needs: enrollment, then the loops.
    func resume() async {
        guard let s = scope, active, !updateRequired, !signOutQuarantined, !deviceKeyUnreadable, !storeOpenUnreadable,
              !pendingDeletesUnreadable, !pendingFolderEraseUnreadable, !localFilesUnreadable,
              !pendingSignOutsUnreadable, !pendingSignOutIntentUnreadable,
              let session = s.stored, !session.invalid, !session.banned, let token = s.token, session.handle != nil
        else { return }
        if !session.enrolled || s.store == nil {
            let (_, result) = await runEnrollment(replaceKey: false)
            do { try result.get() } catch {
                guard s.live else { return }
                Self.logFailure("messages.enroll", error)
                handleSessionError(error, token: token)
                scheduleEnrollRetry(after: error)
                // The card's line says why setup is not moving, and whether a scan can bring the
                // key.
                if let error = error as? APIError, error.isUnknownOutcome {
                    setSetupProblem(error.status == nil ? .offline : .unreachable)
                } else {
                    setSetupProblem(nil)
                }
                if setupStep == .keyMissing || setupStep == .tooManyDevices { await refreshJoinAvailability() }
                return
            }
        }
        guard s.live else { return }
        setSetupProblem(nil)
        emit(.joinedKey(holdsJoinedKey()))
        // A device that can scan says so; the codes other devices show now; a late copy of a key
        // this device replaced is written over.
        Task {
            await self.reportJoinCapable()
            await self.refreshLiveJoins()
            await self.repairSyncedAccountKey()
        }
        // At every activation, beside the loops, and again at every reconnect (`didConnect`), so
        // what another phone changed and a write that failed are settled
        // (docs/messages-account-data.md). The settings go first: a new phone knows the account's
        // trust before its queue meets a contact.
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

    /// Setup that the network stopped (no answer, a 5xx, a rate limit) or that met a conflict tries
    /// again by itself after a rest while Plain is in front; any other refusal does not.
    func scheduleEnrollRetry(after error: any Error) {
        guard let s = scope, s.enrollRetry == nil, let delay = config.enrollRetryDelay, let error = error as? APIError,
              error.isUnknownOutcome || error.status == 429 || error.status == 409
        else { return }
        let key = Self.bound ?? current.key, sleep = config.sleep
        s.enrollRetry = LifecycleGateContext.$heldEngines.withValue([]) {
            Task { [weak self] in
                await sleep(delay)
                guard !Task.isCancelled, let self else { return }
                await self.inSession(key) { await self.retryEnrollment() }
            }
        }
    }

    private func retryEnrollment() async {
        guard let s = scope else { return }
        s.enrollRetry = nil
        guard active, let session = s.stored, !session.enrolled || s.store == nil else { return }
        await resume()
    }

    /// 401 `session_invalid`, 426 and a ban change the account state, whichever call met them (wire
    /// §14). `used`: the token the failed call carried: an answer for a session this device no
    /// longer holds says nothing about the current one. `asksRule` false: the refusal answered the
    /// status call itself, which would otherwise be asked without end.
    func handleSessionError(_ error: any Error, token used: String? = nil, asksRule: Bool = true) {
        guard let error = error as? APIError, let code = error.code else { return }
        if code == "upgrade_required" {
            // Later events must not flip the screen back.
            guard !updateRequired else { return }
            updateRequired = true
            current.revocationClearedThrough = max(current.revocationClearedThrough, current.revocationSeq)
            current.revocation = .none
            current.revocationRetry?.task.cancel()
            current.revocationRetry = nil
            Self.$bound.withValue(current.key) {
                stopLoops()
                emitAccount()
            }
            return
        }
        // Only "this build is too old" holds whatever session the call carried. Without a token in
        // memory, no request for this session could have met a server refusal.
        guard let s = scope, let currentToken = s.token else { return }
        if let used, used != currentToken { return }
        switch code {
        case "session_invalid":
            guard s.stored != nil, s.stored?.invalid != true else { return }
            let reason = Self.endReason(error)
            // A scan-joined phone forgets its joined key on any session end, before any further
            // work or token removal.
            revokeJoinedKey(reason: reason)
            if reason == .accountDeleted {
                // The account was deleted: everything this device holds for it goes, the account
                // key too. At once, with no suspension: exactly the account this answer was about.
                let deleting = s.deletingAccount
                if let account = s.stored.flatMap({ ID16(uuidString: $0.accountID) }) {
                    let askedGeneration = Int(truncatingIfNeeded: s.key.generation)
                    let deleteNotice: MessagesSessionEnd? = deleting ? nil : .accountDeleted
                    let deleteEvent: AccountLifecycle.Event = .deleteAccount(account: account, askedGeneration: askedGeneration)
                    let outcome = MessagesEngine.$bound.withValue(nil) {
                        runLifecycleSyncResult(deleteEvent, notice: deleteNotice)
                    }
                    if outcome.lockTimedOut {
                        // `.recordPendingDelete` is already durable; retry through the async lock
                        // path, so a held countdown lock never drops the deletion (the next
                        // `.start` finishes it if killed).
                        MessagesEngine.$bound.withValue(nil) {
                            LifecycleGateContext.$heldEngines.withValue([]) {
                                _ = Task {
                                    _ = await self.runLocalLifecycleWithAsyncLockRetry(deleteEvent, notice: deleteNotice)
                                }
                            }
                        }
                    }
                }
                return
            }
            // A replacement elsewhere made this device's copy of the key worthless, and it goes on
            // the server's word. A key nothing has settled (made here, iCloud Keychain without it)
            // may be the account's only copy: it stays, as at every end of a session
            // (`eraseLocalNow`).
            if reason == .replaced, let account = session.flatMap({ ID16(uuidString: $0.accountID) }) {
                try? config.secrets.dropSettledLocalCopy(account)
            }
            let computedTag = session.flatMap { ID16(uuidString: $0.accountID) }
                .flatMap { CountdownAccountTag.make(account: $0, readingFrom: config.secrets) }
            let signOutTag = (computedTag?.isEmpty == false) ? computedTag! : CountdownAccountEffectsStore.anyAccountSignOutTag
            persistCountdownSignOutBestEffortSync(for: signOutTag, retiringEpoch: currentBatchEpoch)
            countdownWorkLive = false
            session?.invalid = true
            session?.ended = reason
            session?.queueEnded = true
            endNotice = reason
            // The end is on disk before the token goes: if the session file could not be written,
            // the token kept beside it makes the next start hear the same answer again and finish
            // this.
            let sessionSaved = saveSession()
            // The token goes to the vault (auth §7.8) and becomes the check credential, with no
            // suspension point: sweep any older check first, keep the check, record the server's
            // answer, and delete `.session` only once the vault has recorded it and the session
            // file is saved.
            if let token, let raw = Base64URL.decode(token), let tokenID = AccountLifecycle.tokenID(of: raw) {
                let word = Self.word(error, bare: .cannotSay)
                MessagesEngine.$bound.withValue(nil) {
                    _ = runLifecycleSync(
                        .sessionEnded(tokenID: tokenID, word: word, sessionSaved: sessionSaved),
                        endedTokenRaw: raw
                    )
                }
            }
            let ended = replaceSession(.ended) { old, new in
                new.stored = old.stored
                new.own = old.own
                new.store = old.store.map { SessionStore(base: $0.base) }
                new.carryOwedWrites(from: old)
                // Same account, same store: its pins keep their order.
                new.lastGalleryPinMs = old.lastGalleryPinMs
            }
            Self.$bound.withValue(ended.key) {
                stopLoops()
                emitAccount()
            }
            notifyCountdownSignOut(accountTag: signOutTag)
        case "account_banned":
            // Newer than any status ask under way: their answers say nothing now.
            statusAsks &+= 1
            statusApplied = statusAsks
            s.revocationClearedThrough = max(s.revocationClearedThrough, s.revocationSeq)
            s.revocation = .none
            s.revocationRetry?.task.cancel()
            s.revocationRetry = nil
            guard session?.banned != true else {
                // A rule ask this refusal overtook is asked again: the ban shows its rule.
                if asksRule, session?.bannedRule == nil {
                    LifecycleGateContext.$heldEngines.withValue([]) {
                        _ = Task { _ = try? await self.banRule() }
                    }
                }
                return
            }
            let computedTag = session.flatMap { ID16(uuidString: $0.accountID) }
                .flatMap { CountdownAccountTag.make(account: $0, readingFrom: config.secrets) }
            let signOutTag = (computedTag?.isEmpty == false) ? computedTag! : CountdownAccountEffectsStore.anyAccountSignOutTag
            persistCountdownSignOutBestEffortSync(for: signOutTag, retiringEpoch: currentBatchEpoch)
            countdownWorkLive = false
            countdownEpochBumps &+= 1
            session?.banned = true
            saveSession()
            stopLoops()
            emitAccount()
            notifyCountdownSignOut(accountTag: signOutTag)
            if asksRule {
                LifecycleGateContext.$heldEngines.withValue([]) {
                    _ = Task { _ = try? await self.banRule() }
                }
            }
        default: break
        }
    }

    var vault: ResetProofVault { ResetProofVault(config.secrets) }

    /// What a `session_invalid` answer says of the token it refused (auth §7.8): a proof when the
    /// server says "proof" with whose and when; "cannot say" when the answer cannot be read, or
    /// says "proof" without them; no proof when it gives another reason. `bare` stands for an
    /// answer with no reason: a request that met the end could not say, while the token itself
    /// asked about is the server's no.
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

    /// Throws when `.session` is unreadable, so `.recordAnswer` defers rather than deciding
    /// ownership with `item: nil`.
    func readHolder(for raw: Data) throws -> ResetProofVault.Holder {
        if sessionItemUnreadable {
            throw SecretStoreError.keychain(-25308)
        }
        let item = try config.secrets.readThreeWay(.session).valueOrAbsent()
        return Self.holder(for: raw, session: session, item: item)
    }

    /// Tests.
    func holder(for raw: Data) -> ResetProofVault.Holder {
        Self.holder(for: raw, session: session, item: try? config.secrets.readThreeWay(.session).valueOrAbsent())
    }

    /// `item`: the token in the session's Keychain item, nil when there is none or the Keychain
    /// cannot say: only a file that names it says who is signed in here.
    static func holder(for raw: Data, session: StoredSession?, item: Data?) -> ResetProofVault.Holder {
        guard let session else { return .none }
        let bound = session.tokenID
        return ResetProofVault.Holder(
            fileAccount: ID16(uuidString: session.accountID),
            fileNamesToken: bound != nil && PendingSignOuts.id(of: raw)?.hex == bound,
            fileNamesSignedIn: bound != nil && item.flatMap { PendingSignOuts.id(of: $0)?.hex } == bound
        )
    }

    /// Auth §7.6.
    static func endReason(_ error: APIError) -> MessagesSessionEnd? {
        guard case .http(_, _, let body, _) = error else { return nil }
        struct Body: Decodable { let reason: String? }
        return (try? JSONDecoder().decode(Body.self, from: body))?.reason.flatMap(MessagesSessionEnd.init(rawValue:))
    }

    func setSetupStep(_ step: MessagesSetupStep) {
        guard setupStep != step else { return }
        setupStep = step
        emit(.setupStep(step))
    }

    func stopLoops() {
        stopTransfers()
        endQueueHolds()
        endWaitsBehindFront()
        streamTask?.cancel()
        streamTask = nil
        scope?.collecting?.cancel()
        scope?.waitingPass?.cancel()
        scope?.waitingPass = nil
        outboxTask?.cancel()
        outboxTask = nil
        outboxWake?.finish()
        outboxWake = nil
        scope?.pathTask?.cancel()
        scope?.pathTask = nil
        scope?.friendTimer?.cancel()
        scope?.friendTimer = nil
        scope?.asking?.cancel()
        scope?.asking = nil
        scope?.stopSettingsRetry()
        disarmServerTimeObserverForOutbox()
        cancelCountdownInFlightResetRetry(clearObligation: token == nil)
        cancelCountdownHoldRetry(resetAttempts: token == nil)
        visibleTask?.cancel()
        visibleTask = nil
        setConnection(.offline)
    }

    /// After the session-wide effects. `used`: the token the failed call carried, when the caller
    /// did not go through `authed` (which checks it).
    func surfaced(_ error: any Error, token used: String? = nil, asksRule: Bool = true) -> MessagesError {
        handleSessionError(error, token: used, asksRule: asksRule)
        if let e = error as? MessagesError { return e }
        if let e = error as? APIError { return e.public_ }
        return .server(code: "internal")
    }

    func authed<T: Sendable>(_ body: @Sendable (String) async throws(APIError) -> T) async throws(APIError) -> T {
        guard let s = scope, let token = s.token else { throw .noLocalToken }
        do { return try await body(token) } catch {
            // For a session this device no longer holds: reported as no answer.
            guard s.live, s.token == token else { throw .transport }
            handleSessionError(error, token: token)
            throw error
        }
    }

    /// Hands only session-ending and account-wide refusals from a best-effort call to
    /// `handleSessionError`, bound to the session that sent the request. Other errors are ignored.
    @discardableResult
    func handleBestEffortSessionError(_ error: any Error, session key: SessionKey, token used: String) -> Bool {
        guard let apiError = error as? APIError else { return false }
        let isSessionFailure = apiError.status == 401
            || apiError.code == "session_invalid"
            || apiError.code == "account_banned"
            || apiError.code == "upgrade_required"
        guard isSessionFailure else { return false }
        Self.$bound.withValue(key) {
            handleSessionError(apiError, token: used)
        }
        return true
    }

    /// Nil on any error, still routing session-ending and account-wide refusals to
    /// `handleSessionError` for the session that sent the request.
    @discardableResult
    func bestEffortAuthed<T: Sendable>(
        token explicitToken: String? = nil,
        _ body: @Sendable (String) async throws -> T
    ) async -> T? {
        guard let s = scope, let used = explicitToken ?? s.token else { return nil }
        let key = s.key
        do {
            return try await body(used)
        } catch {
            handleBestEffortSessionError(error, session: key, token: used)
            return nil
        }
    }

    nonisolated func authorizedData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let (key, token) = await boundSessionToken() else { throw MessagesError.notSignedIn }
        return try await Self.$bound.withValue(key) {
            var request = request
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue(clientHeader, forHTTPHeaderField: "Plain-Client")
            let data: Data, response: HTTPURLResponse
            do { (data, response) = try await config.transport.data(for: request) } catch { throw MessagesError.offline }
            if response.statusCode == 401 || response.statusCode == 403 || response.statusCode == 426 {
                await handleSessionError(MessagesAPI.error(status: response.statusCode, data: data, response: response), token: token)
            }
            guard await isSessionLive(key) else { throw MessagesError.notSignedIn }
            return (data, response)
        }
    }

    /// With any session's token, bound to this device or not, banned too (the server's `NeedBanOK`
    /// routes). A 401 ends the session here as for every call; nothing else does. A transport error
    /// comes back as it is, so the caller tells no connection from a timeout.
    nonisolated func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let (key, token) = await anySessionToken() else { throw MessagesError.notSignedIn }
        return try await Self.$bound.withValue(key) {
            var request = request
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue(clientHeader, forHTTPHeaderField: "Plain-Client")
            let data: Data, response: HTTPURLResponse
            do {
                // Bounded: a body past the limit throws as it arrives.
                (data, response) = try await config.transport.data(for: request, limit: FixedChoices.noticesAnswerBytes)
            } catch let error as URLError {
                throw error
            } catch {
                throw MessagesError.offline
            }
            if response.statusCode == 401 || response.statusCode == 426 {
                await handleSessionError(MessagesAPI.error(status: response.statusCode, data: data, response: response), token: token)
            }
            guard await isSessionLive(key) else { throw MessagesError.notSignedIn }
            return (data, response)
        }
    }

    private func anySessionToken() async -> (SessionKey, String)? {
        let wasBooted = bootCompleted
        await boot()
        if wasBooted || hasUnreadableBootState { await reconcileSessionItem() }
        guard !refusesAuthenticatedRequest() else { return nil }
        let key = CommentRequestAccount.sessionKey ?? Self.bound ?? current.key
        return Self.$bound.withValue(key) {
            guard !refusesAuthenticatedRequest() else { return nil }
            guard let s = scope, let stored = s.stored, !stored.invalid, let token = s.token else { return nil }
            if let requiredKey = CommentRequestAccount.sessionKey, s.key != requiredKey { return nil }
            return (key, token)
        }
    }

    private func boundSessionToken() async -> (SessionKey, String)? {
        let wasBooted = bootCompleted
        await boot()
        if wasBooted || hasUnreadableBootState { await reconcileSessionItem() }
        guard !refusesAuthenticatedRequest() else { return nil }
        let key = CommentRequestAccount.sessionKey ?? Self.bound ?? current.key
        return Self.$bound.withValue(key) {
            guard !refusesAuthenticatedRequest() else { return nil }
            guard let s = scope, let stored = s.stored, stored.enrolled, !stored.invalid, let token = s.token else { return nil }
            // Signed only as the session it is bound to, also when no store exists or after a
            // same-store session replacement.
            if let requiredKey = CommentRequestAccount.sessionKey, s.key != requiredKey { return nil }
            if let bound = CommentRequestAccount.store, s.store.map({ ObjectIdentifier($0.base) }) != bound { return nil }
            return (key, token)
        }
    }

    private func isSessionLive(_ key: SessionKey) -> Bool {
        current.key == key && current.live && !refusesAuthenticatedRequest()
    }
}

/// For `publishAll`'s test hook.
enum PublishStage: Sendable { case beforeRead, afterRead }

/// For its test hook.
enum SendReadStage: Sendable { case conversation, draft, store }

/// Whether the running task is inside a round of `publishAll`.
enum PublishRound {
    @TaskLocal static var inside = false
}

/// Lock-free, so the main thread takes no lock while the engine knows an attach is in progress.
final class CountdownAttachCounter: Sendable {
    private let count = Atomic<Int>(0)
    func increment() { _ = count.wrappingAdd(1, ordering: .acquiringAndReleasing) }
    func decrement() { _ = count.wrappingSubtract(1, ordering: .acquiringAndReleasing) }
    var isNonZero: Bool { count.load(ordering: .acquiring) > 0 }
}

/// Held by the running task, so nested lifecycle runs on the same engine go on inside the same turn
/// without deadlocking.
enum LifecycleGateContext {
    @TaskLocal static var heldEngines: Set<UUID> = []
}
