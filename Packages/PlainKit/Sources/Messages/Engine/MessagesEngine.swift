import BrowserCore
import Foundation
import MessagesCore
import PerfSignposts
import PlainSQLite
import SQLite3
import Synchronization
import os

/// What the live engine is built from. Every outside thing is a seam, so tests script them.
struct MessagesEngineConfiguration: Sendable {
    var server: FixedChoices.MessagesServer
    /// Plain Team's account on this server (`FixedChoices.plainTeam`): its `team` marks are kept
    /// and its `team_a` answers handed to the service. Nil: no account is Plain Team.
    var plainTeam: ID16?
    /// Plain Team's account key as the app ships it (the trust anchor, design §6.2): its marks and
    /// answers are kept, and anything is sealed to it, only while its pinned key is this one.
    var plainTeamKey: Data?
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
    /// Session-owned revocation retry waits (`scheduleRevocationRetry`); nil falls back to `sleep`.
    /// Tests inject this separately when verifying stream-reconnect and revocation-retry backoff independently.
    var revocationSleep: (@Sendable (TimeInterval) async -> Void)? = nil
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
    /// How long Sign Out waits for its best-effort pre-erase flush (`FixedChoices`); tests shorten it.
    var signOutFlushWait: TimeInterval = FixedChoices.messagesSignOutFlushWait
    /// Shortens a long countdown message for its Live Activity, on this device (the app's
    /// on-device model). Nil: the card cuts the text at a word.
    var countdownLabelShortener: (any CountdownLabelShortening)? = nil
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
    /// Public key (hex) of a scan-joined key whose session met a `session_invalid` or revoked
    /// stream (design §13 [r22]). Blocks any lookup or later sign-in of the same account from
    /// reusing that key until a newer scan verifies and saves a fresh checkpoint for it.
    var joinRevoked: String?
    /// The id of the session's token (`PendingSignOuts.id`), written with it at sign-in. The file
    /// and the Keychain item are written apart, and either can fail, so this file names the
    /// account of that token only: an older build's file (no id) or one left from another
    /// session names no token's owner (review rx-adv16).
    var tokenID: String?

    /// The session that scanned ended (or met a `session_invalid` or revoked stream), or the
    /// session is gone without a word: a key a scan brought has nothing left to serve, and
    /// without its checkpoint no later session of the account takes it up again (it goes as an
    /// orphan at the next setup), whatever happened to the note that deletes it.
    mutating func dropJoinCheckpoint() {
        joinCheckpointVersion = nil
        joinCheckpointHash = nil
        joinCheckpointKey = nil
    }

    /// A block list sync that could not finish goes again (`MessagesEngine.blocksSyncOwed`).
    var blocksSyncOwed: Bool?
    /// A new name or photo the conversations are still owed because a write failed
    /// (`MessagesEngine.resumeProfileAnnounce`). Here, so it outlives the run.
    var profileAnnounceOwed: ProfileAnnounceOwed?
}

/// What is left of an announcement of the account's name and photo (`announceProfile`).
struct ProfileAnnounceOwed: Codable, Sendable, Equatable {
    /// The photo was removed: `no_avatar` goes even where this device never sent one.
    var removed: Bool
    /// Every conversation is marked as owing the profile: only the ones that still do are left.
    /// Marking them again would send it twice.
    var marked: Bool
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
    /// Who may open the help log: closed before a signed-out account's files go, open while an
    /// account is ready (Codex r29).
    nonisolated let teamLogGate: TeamLogGate? = TeamLogGate(open: false)
    static let log = Logger(subsystem: "dev.abrahamgonzalez.plainbrowser", category: "messages")

    private final class DroppedHistoryRowLogBox: Sendable {
        let hook = Mutex<(@Sendable (String) -> Void)?>(nil)
    }

    private static let droppedHistoryRowLogBox = DroppedHistoryRowLogBox()

    /// Test seam: receives the exact line logged when `accountDataLeftovers()` drops an unsendable
    /// `history_out` row (`parse`, `seal`, or `idMismatch`). Nil in production. // test seam
    nonisolated static var droppedHistoryRowLog: (@Sendable (String) -> Void)? {
        get { droppedHistoryRowLogBox.hook.withLock { $0 } }
        set { droppedHistoryRowLogBox.hook.withLock { $0 = newValue } }
    }

    private final class UnsendableLeftoversLogBox: Sendable {
        let hook = Mutex<(@Sendable (String) -> Void)?>(nil)
    }

    private static let unsendableLeftoversLogBox = UnsendableLeftoversLogBox()

    /// Test seam: receives the exact line logged when `accountDataLeftovers(strict: true)` skips
    /// unsent history rows because the account key cannot arrive (`key_absent` or `key_replaced`).
    /// Nil in production. // test seam
    nonisolated static var unsendableLeftoversLog: (@Sendable (String) -> Void)? {
        get { unsendableLeftoversLogBox.hook.withLock { $0 } }
        set { unsendableLeftoversLogBox.hook.withLock { $0 = newValue } }
    }

    private final class DroppedForeignLeftoversLogBox: Sendable {
        let hook = Mutex<(@Sendable (String) -> Void)?>(nil)
    }

    private static let droppedForeignLeftoversLogBox = DroppedForeignLeftoversLogBox()

    /// Test seam: receives the exact line logged when a leftovers file belonging to another account
    /// is dropped. Nil in production. // test seam
    nonisolated static var droppedForeignLeftoversLog: (@Sendable (String) -> Void)? {
        get { droppedForeignLeftoversLogBox.hook.withLock { $0 } }
        set { droppedForeignLeftoversLogBox.hook.withLock { $0 = newValue } }
    }

    private final class UnprovenOwnerLeftoversLogBox: Sendable {
        let hook = Mutex<(@Sendable (String) -> Void)?>(nil)
    }

    private static let unprovenOwnerLeftoversLogBox = UnprovenOwnerLeftoversLogBox()

    /// Test seam: receives the exact line logged when `performSignOutOnServer` refuses to send a
    /// leftovers file because the pending token's account cannot be proven. Nil in production. // test seam
    nonisolated static var unprovenOwnerLeftoversLog: (@Sendable (String) -> Void)? {
        get { unprovenOwnerLeftoversLogBox.hook.withLock { $0 } }
        set { unprovenOwnerLeftoversLogBox.hook.withLock { $0 = newValue } }
    }

    private final class SwitchSkippedLeftoversLogBox: Sendable {
        let hook = Mutex<(@Sendable (String) -> Void)?>(nil)
    }

    private static let switchSkippedLeftoversLogBox = SwitchSkippedLeftoversLogBox()

    /// Test seam: receives the exact line logged when a confirmed account switch skips capturing
    /// leftovers because the Keychain `.session` token cannot be proven to match `session.json`.
    /// Nil in production. // test seam
    nonisolated static var switchSkippedLeftoversLog: (@Sendable (String) -> Void)? {
        get { switchSkippedLeftoversLogBox.hook.withLock { $0 } }
        set { switchSkippedLeftoversLogBox.hook.withLock { $0 = newValue } }
    }

    private final class LedgerRecoveryLogBox: Sendable {
        let hook = Mutex<(@Sendable (String) -> Void)?>(nil)
    }

    private static let ledgerRecoveryLogBox = LedgerRecoveryLogBox()

    /// Test seam: receives the exact line logged by `logLedgerRecovery(file:step:outcome:)`.
    /// Nil in production. // test seam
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

    /// Test seam: replaces `keys.sealRecord(_:)` inside `accountDataLeftovers()` when set
    /// (DEBUG builds only). Nil by default. // test seam
    nonisolated static var historyRecordSealerOverride: (@Sendable (HistoryRecord) throws -> (id: Data, blob: Data))? {
        get { historyRecordSealerOverrideBox.hook.withLock { $0 } }
        set { historyRecordSealerOverrideBox.hook.withLock { $0 = newValue } }
    }
    #endif

    /// Logs one line for a deterministically unsendable `history_out` row dropped during Sign Out,
    /// containing only the hex record id and public reason (`parse`, `seal`, or `idMismatch`) and no
    /// row content (round 14, B4).
    nonisolated static func logDroppedHistoryOutRow(recordID: Data, reason: String) {
        let recordIDHex = Hex.encode(recordID)
        let line = "messages.signOut dropped unsendable history_out row id=\(recordIDHex) reason=\(reason)"
        log.error("messages.signOut dropped unsendable history_out row id=\(recordIDHex, privacy: .public) reason=\(reason, privacy: .public)")
        droppedHistoryRowLog?(line)
    }

    /// Logs one public line when `accountDataLeftovers(strict: true)` proceeds without unsent
    /// history rows because the account key cannot arrive (`key_absent` or `key_replaced`),
    /// carrying only the row count (or `unknown` when counting failed) and reason (no ids, no
    /// content).
    nonisolated static func logUnsendableLeftovers(rows: Int?, reason: String) {
        let countText = rows.map(String.init) ?? "unknown"
        let line = "messages.leftovers unsendable rows=\(countText) reason=\(reason)"
        log.error("messages.leftovers unsendable rows=\(countText, privacy: .public) reason=\(reason, privacy: .public)")
        unsendableLeftoversLog?(line)
    }

    /// Logs one public line when a leftovers file belonging to another account is dropped
    /// (no account ids, no content).
    nonisolated static func logDroppedForeignLeftovers() {
        let line = "messages.leftovers dropped foreign file"
        log.error("messages.leftovers dropped foreign file")
        droppedForeignLeftoversLog?(line)
    }

    /// Logs one public line when a leftovers file is kept unsent because the pending token's
    /// account cannot be proven (no account ids, no content).
    nonisolated static func logUnprovenOwnerLeftovers() {
        let line = "messages.leftovers unproven owner"
        log.error("messages.leftovers unproven owner")
        unprovenOwnerLeftoversLog?(line)
    }

    /// Logs one public line when a confirmed account switch skips capturing leftovers because the
    /// Keychain `.session` token cannot be proven to match `session.json` (no ids, no content).
    nonisolated static func logSwitchSkippedLeftoversCapture(reason: String) {
        let line = "messages.leftovers switch skipped capture reason=\(reason)"
        log.error("messages.leftovers switch skipped capture reason=\(reason, privacy: .public)")
        switchSkippedLeftoversLog?(line)
    }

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
    nonisolated let engineID: UUID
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

    enum Replacement {
        case adoptSameAccount, adoptOtherAccount, erase, ended, startFresh
    }

    var current: AccountSession
    private var generations: UInt64 = 0
    /// Additional monotonic bumps for in-place countdown session-epoch transitions (ban/unban)
    /// that do not call `replaceSession`.
    var countdownEpochBumps: UInt64 = 0
    /// Monotonic session epoch incremented on every session replacement, erase, ban, or unban.
    var sessionEpoch: Int { Int(truncatingIfNeeded: current.key.generation &+ countdownEpochBumps) }
    /// Effective session epoch for countdown journal fencing and orphan sweeps.
    var currentBatchEpoch: Int { sessionEpoch }
    @TaskLocal static var bound: SessionKey?
    /// Explicit, narrow bypass set only by the foreground Sign Out retry (`performPendingSignOutIntent`)
    /// so its flush and leftovers pass through session-work admission while `signOutQuarantined` is true.
    @TaskLocal static var signOutRetry = false
    /// Scopes `signOutRetry` inside `flushBeforeSignOut` to the active wait window so a flush task
    /// that outlives the deadline cannot start authenticated requests while quarantined (round 16, item 6).
    @TaskLocal static var signOutRetryFlushID: UUID?

    var allowsSignOutRetry: Bool {
        guard Self.signOutRetry else { return false }
        if let flushID = Self.signOutRetryFlushID {
            return activeSignOutRetryFlushes.contains(flushID)
        }
        return true
    }

    /// Single structural predicate for `MessagesAPI.refusesToken` (round 16, item 6).
    func refusesAuthenticatedRequest() -> Bool {
        signOutQuarantined && !allowsSignOutRetry
    }

    var scope: AccountSession? {
        guard let bound = Self.bound else { return current }
        return bound == current.key && current.live ? current : nil
    }

    var currentSessionKey: SessionKey { current.key }
    var hasLiveScope: Bool { scope != nil }

    /// Runs `body` bound to the current session and throws `.notSignedIn` if the session retired
    /// before `body` returned (design §13 [r24]) or is quarantined for a remembered Sign Out.
    func withSession<T>(_ body: () async throws -> T) async throws -> T {
        guard !refusesAuthenticatedRequest() else { throw MessagesError.notSignedIn }
        let key = Self.bound ?? current.key
        let value = try await Self.$bound.withValue(key) { try await body() }
        guard current.key == key, current.live, !refusesAuthenticatedRequest() else { throw MessagesError.notSignedIn }
        return value
    }

    /// Non-throwing variant of `withSession`: returns `orElse` if the bound session retired
    /// or is quarantined for a remembered Sign Out.
    func withSession<T>(orElse fallback: T, _ body: () async -> T) async -> T {
        guard !refusesAuthenticatedRequest() else { return fallback }
        let key = Self.bound ?? current.key
        let value = await Self.$bound.withValue(key) { await body() }
        guard current.key == key, current.live, !refusesAuthenticatedRequest() else { return fallback }
        return value
    }

    /// Typed-throws variant of `withSession`: throws `orThrow` if the bound session retired
    /// or is quarantined for a remembered Sign Out.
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

    /// Runs a session-replacing operation bound to the current key; accepts the successor key
    /// returned by `body` (design §14 [r36]). Refuses while quarantined unless inside `signOutRetry`.
    func withReplacingSession(_ body: () async throws -> SessionKey) async throws {
        guard !refusesAuthenticatedRequest() else { throw MessagesError.notSignedIn }
        let key = Self.bound ?? current.key
        let successor = try await Self.$bound.withValue(key) { try await body() }
        guard current.key == successor, current.live else { throw MessagesError.notSignedIn }
    }

    /// Runs `body` bound to `key` when that session is still the current live one; returns at
    /// once otherwise. Escaping callbacks (progress handlers, timers, delegates) enter through
    /// this (design §2 [r7]). Refuses while quarantined unless inside `signOutRetry`.
    func inSession(_ key: SessionKey?, _ body: @Sendable () async -> Void) async {
        guard let key, current.key == key, current.live, !refusesAuthenticatedRequest() else { return }
        await Self.$bound.withValue(key) { await body() }
    }

    /// Replaces `current` atomically with no suspension: builds the successor, runs `carry`,
    /// retires the old session, installs the successor, emits any listener-visible per-session
    /// state that changed, and sets `connection = .offline` under the new session key.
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
    /// Tests: the session file's writes fail (a full disk), so what must survive one is checked.
    var sessionFileWriteFails = false
    func setSessionFileWriteFails(_ value: Bool) { sessionFileWriteFails = value }
    /// Tests: fails the next `n` reads of `session.json` (0 = normal reads) so transient
    /// cold-start read failures are exercised without mutating file permissions (R4-C1/A1).
    var sessionFileReadFailuresRemaining = 0 // test seam
    func setSessionFileReadFailuresRemaining(_ count: Int) { sessionFileReadFailuresRemaining = count } // test seam
    /// Tests: removing `session.json` fails, so unfinished delete cleanup is exercised (F5).
    var sessionFileRemoveFails = false
    func setSessionFileRemoveFails(_ value: Bool) { sessionFileRemoveFails = value }
    /// Tests: removing store files (`messages.sqlite`, sidecars, `Attachments`) fails, so
    /// unfinished delete cleanup and store-open gating are exercised (F5, design §13 [r31]).
    var storeFileRemoveFails = false
    func setStoreFileRemoveFails(_ value: Bool) { storeFileRemoveFails = value }
    /// Tests: fails the next `n` calls to `openStore` (0 = normal opens) so transient store-open
    /// recovery during foreground Sign Out retry is exercised (round 16, item 1). // test seam
    var storeOpenFailuresRemaining = 0 // test seam
    func setStoreOpenFailuresRemaining(_ count: Int) { storeOpenFailuresRemaining = count } // test seam
    /// Tests: removing `profile-photo.jpg` fails, so cross-account profile-photo clearance and
    /// adoption blocking are exercised (A5).
    var profilePhotoRemoveFails = false
    func setProfilePhotoRemoveFails(_ value: Bool) { profilePhotoRemoveFails = value }
    #if DEBUG
    /// Tests: fails the next `n` reads of the `history.rescan-deletions` flag (0 = normal reads)
    /// so a failed rescan flag read is exercised. // test seam
    var historyRescanFlagReadFailuresRemaining = 0 // test seam
    func setHistoryRescanFlagReadFailuresRemaining(_ count: Int) { historyRescanFlagReadFailuresRemaining = count } // test seam
    /// Tests: holds `.profile` events in `emit(_:)` until released so tests do not depend on
    /// event-stream delivery timing. // test seam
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
    /// Tests: `signouts.json` writes fail while reads still succeed, so Keychain-only pending
    /// sign-outs are exercised even when `.listOrphan` cannot write the list.
    var pendingSignOutsWriteFails = false
    func setPendingSignOutsWriteFails(_ value: Bool) { pendingSignOutsWriteFails = value }
    /// Tests: writing `pending-folder-erase` fails, so durable marker failure before erase is
    /// exercised (C4/A4).
    var pendingFolderEraseWriteFails = false
    func setPendingFolderEraseWriteFails(_ value: Bool) { pendingFolderEraseWriteFails = value }
    /// Tests: reading `pending-folder-erase` throws, so uncertain marker state during stale
    /// deletion is exercised (A3).
    var pendingFolderEraseReadFails = false
    func setPendingFolderEraseReadFails(_ value: Bool) { pendingFolderEraseReadFails = value }
    /// Tests: fails the next `n` reads of `pending-folder-erase` (0 = normal reads).
    var pendingFolderEraseReadFailuresRemaining = 0 // test seam
    func setPendingFolderEraseReadFailuresRemaining(_ count: Int) { pendingFolderEraseReadFailuresRemaining = count } // test seam
    /// Tests: fails the next `n` reads of `pending-deletes.json` (0 = normal reads).
    var pendingDeletesReadFailuresRemaining = 0 // test seam
    func setPendingDeletesReadFailuresRemaining(_ count: Int) { pendingDeletesReadFailuresRemaining = count } // test seam
    /// Tests: fails the next `n` reads of `profile-photo.jpg` (0 = normal reads).
    var profilePhotoReadFailuresRemaining = 0 // test seam
    func setProfilePhotoReadFailuresRemaining(_ count: Int) { profilePhotoReadFailuresRemaining = count } // test seam
    /// Tests: fails the next `n` reads of `forget-local-key` (0 = normal reads).
    var forgetLocalKeyReadFailuresRemaining = 0 // test seam
    func setForgetLocalKeyReadFailuresRemaining(_ count: Int) { forgetLocalKeyReadFailuresRemaining = count } // test seam
    /// Tests: fails the next `n` reads of `signout-<id>.json` (0 = normal reads).
    var leftoversReadFailuresRemaining = 0 // test seam
    func setLeftoversReadFailuresRemaining(_ count: Int) { leftoversReadFailuresRemaining = count } // test seam
    /// Tests: fails the next `n` writes of `signout-<id>.json` (0 = normal writes).
    var leftoversWriteFailuresRemaining = 0 // test seam
    func setLeftoversWriteFailuresRemaining(_ count: Int) { leftoversWriteFailuresRemaining = count } // test seam
    /// Tests: fails the next `n` modification-date attribute reads in `sweepAttachmentFiles` (0 = normal reads).
    var fileModDateReadFailuresRemaining = 0 // test seam
    func setFileModDateReadFailuresRemaining(_ count: Int) { fileModDateReadFailuresRemaining = count } // test seam
    /// Tests: counts `readPendingFolderErase()` calls to verify planner and executor share one read (A3).
    var pendingFolderEraseReads = 0
    /// Tests: counts client/conversation UUID parses at the `sendOutcome` / `storeOutcome` boundary (R3-C7, R4-A3).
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

    /// Closes and clears the active session's store.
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
    var offered: [ID16: (at: UInt64, devices: [ID16: AudiencePlanner.Offered])] {
        get { scope?.offered ?? [:] }
        set { scope?.offered = newValue }
        _modify {
            if let s = scope { yield &s.offered } else { var scratch: [ID16: (at: UInt64, devices: [ID16: AudiencePlanner.Offered])] = [:]; yield &scratch }
        }
    }

    // Loops.
    var booted = false
    /// True only once `bootOnce()` has finished opening the store and reconciling the session (A6).
    private var bootCompleted = false
    private var bootTask: Task<Void, Never>?
    var active = false
    /// The network costs nothing (`NetworkPath.isFree`): an open chat's large videos may load.
    var networkIsFree = false
    /// Goes up each time Plain leaves the screen: work that failed across a leaving was cut short
    /// by iOS, not refused (`retryLater`).
    var timesLeft = 0
    /// The gallery's background link finder is running (one pass per activation).
    var galleryLinksRunning = false
    /// The package mention finder's pass is under way (`findPackageMentionsInBackground`).
    var packageMentionsRunning = false
    /// A drain of gone messages' pins is on its way (`dropGonePins`).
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
    /// Invoked by `markCountdownTapsLostBestEffortSync`'s async lock-timeout retry loop before
    /// each retry attempt `(retiringEpoch, attempt)` so tests can deterministically interleave
    /// re-adoption and new-tap appends during backoff.
    var onCountdownTapRetirementRetry: (@Sendable (Int, Int) async -> Void)?
    /// Forces the next `n` calls to `markCountdownActionInFlight` to fail as a transient SQLite
    /// write failure so automatic countdown hold-retry wakes can be pinned.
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
    /// The conversations on screen now; the last shown is the one the countdowns ask for.
    var visibleConversations: [ID16] { scope?.visibleConversations ?? [] }
    var visibleConversation: ID16? { visibleConversations.last }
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
    /// Countdown messages whose short Live Activity text is being made now ("<sender>/<client>"),
    /// so one message is shortened once at a time.
    var countdownShortLabelsInFlight: Set<String> = []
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
    var snapshotInputs: SnapshotInputs? {
        get { scope?.snapshotInputs }
        set { scope?.snapshotInputs = newValue }
        _modify {
            if let s = scope { yield &s.snapshotInputs } else { var scratch: SnapshotInputs? = nil; yield &scratch }
        }
    }
    /// A snapshot write is under way; another asked meanwhile runs once it ends, so an older
    /// read never lands after a newer one.
    var snapshotWriting = false
    /// Plain Team's picture for the extensions: the app icon in use, as a PNG the app hands over
    /// (`setPlainTeamPicture`). Nil: Plain Team shows whatever its account has, as anyone.
    var plainTeamPicture: Data?
    var snapshotAgain = false
    /// A forced write is owed: the write after the one under way writes whatever it holds.
    var snapshotForced = false
    /// The session key of the newest snapshot request; each pass runs bound to it (design §9 [r15]).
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
    var uploadTasks: [Int64: Task<Void, Never>] {
        get { scope?.uploadTasks ?? [:] }
        set { scope?.uploadTasks = newValue }
        _modify {
            if let s = scope { yield &s.uploadTasks } else { var scratch: [Int64: Task<Void, Never>] = [:]; yield &scratch }
        }
    }
    var openChatLoads: [Int64: ID16] { scope?.openChatLoads ?? [:] }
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
    var cancelledPendingAdmissionCount: Int { scope?.pendingAdmissions.cancelledCount ?? 0 }
    /// An in-memory store's files (tests, previews): a folder of this engine's own, removed with it.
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
    /// Tests only: called inside a batched `store.write` transaction in `MessagesEngine+History`
    /// right before writing `history.cursor` (throwing rolls back the batch transaction).
    /// Unlike `applyAfterCommit` and `applyAfterWrite`, this does not disable batching.
    var historyBatchBeforeCommitForTest: (@Sendable () throws -> Void)?
    func setHistoryBatchBeforeCommitForTest(_ hook: (@Sendable () throws -> Void)?) {
        historyBatchBeforeCommitForTest = hook
    }
    /// Tests only: called inside a batched `store.write` transaction in `MessagesEngine+Receive`
    /// right before returning (throwing rolls back the batch transaction).
    /// Unlike `queueRowBeforeHandle`, `applyAfterCommit` and `applyAfterWrite`, this does not
    /// disable batching.
    var queueBatchBeforeCommitForTest: (@Sendable () throws -> Void)?
    func setQueueBatchBeforeCommitForTest(_ hook: (@Sendable () throws -> Void)?) {
        queueBatchBeforeCommitForTest = hook
    }
    /// Tests only: called in `MessagesEngine+Receive` after staging a row into a batch, so tests
    /// can exercise early-exit / abandonment paths without disabling batching.
    var queueBatchAfterStageForTest: (@Sendable (Int) async -> Void)?
    func setQueueBatchAfterStageForTest(_ hook: (@Sendable (Int) async -> Void)?) {
        queueBatchAfterStageForTest = hook
    }
    #endif
    /// Tests only: called in `enroll` right after its first store write commits, before the live check.
    var enrollAfterStoreWrite: (@Sendable () async -> Void)?
    func setEnrollAfterStoreWrite(_ hook: (@Sendable () async -> Void)?) { enrollAfterStoreWrite = hook }
    /// Tests only: called in `storeMedia` during the detached staging copy, before the admission write.
    var stagingHook: (@Sendable () async -> Void)?
    func setStagingHook(_ hook: (@Sendable () async -> Void)?) { stagingHook = hook }
    /// Tests only: called in `storeMedia` synchronously right before submitting its admission DB write.
    var admissionWriteSubmittedForTest: (@Sendable () -> Void)?
    func setAdmissionWriteSubmittedForTest(_ hook: (@Sendable () -> Void)?) { admissionWriteSubmittedForTest = hook }
    /// Tests only: called inside the admission DB transaction right before `claimCommit()`.
    var admissionWriteBeforeClaimForTest: (@Sendable () -> Void)?
    func setAdmissionWriteBeforeClaimForTest(_ hook: (@Sendable () -> Void)?) { admissionWriteBeforeClaimForTest = hook }
    /// Tests only: called inside the admission DB transaction right after `claimCommit()` succeeds,
    /// before moving files or inserting rows.
    var admissionWriteAfterClaimForTest: (@Sendable () -> Void)?
    func setAdmissionWriteAfterClaimForTest(_ hook: (@Sendable () -> Void)?) { admissionWriteAfterClaimForTest = hook }
    /// Tests only: called during a send's initial conversation, draft, or store read before writing.
    var sendReadHookForTest: (@Sendable (SendReadStage) async -> Void)?
    func setSendReadHookForTest(_ hook: (@Sendable (SendReadStage) async -> Void)?) { sendReadHookForTest = hook }
    /// Tests only: called synchronously right before Undo Send or local Delete submits its durable DB write.
    var durableCancelSubmittedForTest: (@Sendable () -> Void)?
    func setDurableCancelSubmittedForTest(_ hook: (@Sendable () -> Void)?) { durableCancelSubmittedForTest = hook }
    /// Tests only: called in `bootOnce()` after `booted` becomes true and before opening the store.
    var bootBeforeStoreOpenHookForTest: (@Sendable () async -> Void)?
    func setBootBeforeStoreOpenHookForTest(_ hook: (@Sendable () async -> Void)?) { bootBeforeStoreOpenHookForTest = hook }
    /// Tests only: called inside `AttachmentCipher.openFile` after hashing the source and before creating its destination.
    var decryptBeforeCreateHook: (@Sendable () -> Void)?
    func setDecryptBeforeCreateHook(_ hook: (@Sendable () -> Void)?) { decryptBeforeCreateHook = hook }
    /// Tests only: called when a download that reached decryption finishes (after post-decryption handling).
    var decryptAfterFinishForTest: (@Sendable () -> Void)?
    func setDecryptAfterFinishForTest(_ hook: (@Sendable () -> Void)?) { decryptAfterFinishForTest = hook }
    /// Tests only: stands in for `MediaPreparer.prepareVideo` (source, staging folder).
    var prepareVideoForTest: (@Sendable (URL, URL) async throws -> MediaPreparer.Prepared)? // test seam
    func setPrepareVideoForTest(_ work: (@Sendable (URL, URL) async throws -> MediaPreparer.Prepared)?) { prepareVideoForTest = work } // test seam
    /// Tests only: called inside `MediaPreparer.preparePhoto` after decoding pixels and before creating its destination.
    var prepareBeforeCreateHook: (@Sendable () -> Void)? // test seam
    func setPrepareBeforeCreateHook(_ hook: (@Sendable () -> Void)?) { prepareBeforeCreateHook = hook } // test seam
    /// Tests only: called inside `MediaPreparer.preparePhoto` right after finalizing its destination, before returning.
    var prepareAfterCreateHook: (@Sendable () -> Void)? // test seam
    func setPrepareAfterCreateHook(_ hook: (@Sendable () -> Void)?) { prepareAfterCreateHook = hook } // test seam
    /// Tests only: called when an upload that reached detached media preparation finishes (after post-prepare handling).
    var prepareAfterFinishForTest: (@Sendable () -> Void)? // test seam
    func setPrepareAfterFinishForTest(_ hook: (@Sendable () -> Void)?) { prepareAfterFinishForTest = hook } // test seam
    /// Tests only: called after an upload progress callback finishes its `inSession` check.
    var uploadProgressHandledForTest: (@Sendable (Double) async -> Void)?
    func setUploadProgressHandledForTest(_ hook: (@Sendable (Double) async -> Void)?) { uploadProgressHandledForTest = hook }
    /// Tests only: called during damaged-ledger recovery right before step 3's worst-case local
    /// data erase, after step 1's history flush and step 2's `.damaged` move. // test seam
    var ledgerRecoveryBeforeEraseForTest: (@Sendable () async -> Void)? // test seam
    func setLedgerRecoveryBeforeEraseForTest(_ hook: (@Sendable () async -> Void)?) { ledgerRecoveryBeforeEraseForTest = hook } // test seam
    #if DEBUG
    /// Tests only: called during damaged-ledger recovery right after step 2's `.damaged` rename
    /// (after `ledgerRecoveryBeforeEraseForTest`). Returning `true` aborts recovery immediately
    /// to simulate a crash after step 2. // test seam
    var ledgerRecoveryAbortAfterMoveForTest: (@Sendable () async -> Bool)? // test seam
    func setLedgerRecoveryAbortAfterMoveForTest(_ hook: (@Sendable () async -> Bool)?) { ledgerRecoveryAbortAfterMoveForTest = hook } // test seam
    /// Tests only: every wait a history retry was scheduled with, in order. // test seam
    var historyRetryDelaysForTest: [TimeInterval] = [] // test seam
    func historyRetryDelaysRecorded() -> [TimeInterval] { historyRetryDelaysForTest } // test seam
    /// Tests only: every wait a rate-limited history read was retried after, in order. // test seam
    var historyReadLimitDelaysForTest: [TimeInterval] = [] // test seam
    func historyReadLimitDelaysRecorded() -> [TimeInterval] { historyReadLimitDelaysForTest } // test seam
    /// Tests only: whether this session stopped its history retries (HistoryRetry). // test seam
    func historyRetryStoppedForTest() -> Bool { scope?.historyRetry.stopped ?? false } // test seam
    /// Tests only: whether this session's history stop is terminal (HistoryRetry). // test seam
    func historyRetryTerminalForTest() -> Bool { scope?.historyRetry.terminal ?? false } // test seam
    func historyReadPassesForTest() -> UInt64 { scope?.historyReadPasses ?? 0 } // test seam
    /// Tests only: stops this session's history retries as a busy spell past the last wait would. // test seam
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
    /// Monotonic unix milliseconds for gallery pins made on this device (`nextGalleryPinMs`).
    /// Held by the account's session: a pin of another account still finishing after a switch
    /// reads and moves nothing of this one's.
    var lastGalleryPinMs: UInt64 {
        get { scope?.lastGalleryPinMs ?? 0 }
        set { scope?.lastGalleryPinMs = newValue }
    }
    #if DEBUG
    /// Test seam: runs in `setGalleryPinned` right after the unpin's local-only lookup. // test seam
    var galleryPinAfterLookupForTest: (@Sendable () async -> Void)? // test seam
    func setGalleryPinAfterLookupForTest(_ work: (@Sendable () async -> Void)?) { galleryPinAfterLookupForTest = work } // test seam
    /// Test seam: runs in `setGalleryPinned` right before a pin takes its time. // test seam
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
        get { scope?.historyFlushScheduled ?? false }
        set { scope?.historyFlushScheduled = newValue }
        _modify {
            if let s = scope { yield &s.historyFlushScheduled } else { var scratch = false; yield &scratch }
        }
    }
    var historyRefreshed: Set<ID16> {
        get { scope?.historyRefreshed ?? [] }
        set { scope?.historyRefreshed = newValue }
        _modify {
            if let s = scope { yield &s.historyRefreshed } else { var scratch: Set<ID16> = []; yield &scratch }
        }
    }

    // Sign-in and enrollment in progress.
    /// Bumped whenever the vault is emptied (Delete Account, another account signed in): an answer
    /// that left before never writes into it after (`checkEndedAccount`).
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
    /// Why the session ended (`MessagesSessionEnd`), until read or signed in again. Kept here
    /// too because an account deleted elsewhere leaves no session to keep it in.
    var endNotice: MessagesSessionEnd?
    /// The server refused this build (426): it stays so until Plain is updated (a new process).
    var updateRequired = false
    var deletingAccount: Bool {
        get { scope?.deletingAccount ?? false }
        set { scope?.deletingAccount = newValue }
        _modify {
            if let s = scope { yield &s.deletingAccount } else { var scratch = false; yield &scratch }
        }
    }
    /// The ids of sign-outs the server has not confirmed (their tokens are Keychain items), when
    /// there is no folder to keep them in (tests).
    var memorySignOuts: [String] = []
    /// Token ids the server last said are live (200 on `/v1/account/status`), or live signed-out
    /// tokens whose pending sign-out could not be persisted yet (`AccountLifecycle.State`).
    var liveTokens: Set<ID16> = []
    /// Accounts whose Delete Account (`deleteEverything` / local file erase) did not finish yet,
    /// when there is no folder to keep them in (tests).
    var memoryPendingDeletes: [ID16: AccountLifecycle.PendingDelete] = [:]
    /// Last known pending-delete records, kept synced with disk so `accountState` and boot never
    /// surface "Sign in again" for a deleted account whose stale `session.json` failed to unlink.
    var cachedPendingDeletes: [ID16: AccountLifecycle.PendingDelete] = [:]
    /// Outstanding non-delete folder erase obligation when there is no folder (tests, C6/A5).
    var memoryPendingFolderErase = false
    /// Last known non-delete folder erase obligation, kept synced with disk so `accountState` and
    /// boot never surface an interrupted switch or erase as live or "Sign in again".
    var cachedPendingFolderErase = false
    /// True when reading or decoding `session.json` failed rather than confirming absence (R4-C1/A1).
    /// While true, local file ownership is unknown: store open and adoption stay blocked, no erase
    /// is planned, and `reconcileSessionItem()` retries reading `session.json`.
    var sessionFileUnreadable = false
    /// True when the Keychain `.session` read threw rather than returning absent (F2).
    /// While true, the session's standing is unknown (not ended) and `.sessionItem` is reported
    /// unreadable to `AccountLifecycle`.
    var sessionItemUnreadable = false
    /// True when reading Keychain `.deviceKey` threw during `openEnrolledStore`: standing is
    /// unknown rather than missing, so enrollment stays blocked and `reconcileSessionItem()`
    /// retries opening the existing store instead of re-enrolling as a new device.
    var deviceKeyUnreadable = false
    /// True when opening or reading the enrolled store threw a non-mismatch error during
    /// `openEnrolledStore`: store open stays blocked and retries instead of re-enrolling.
    var storeOpenUnreadable = false
    /// True when `readPendingDeletes()` threw at boot: delete state is unknown, so boot stays
    /// blocked in `.loading` and `reconcileSessionItem()` retries before opening or adopting.
    var pendingDeletesUnreadable = false
    /// True when `readPendingFolderErase()` threw at boot: folder-erase state is unknown, so boot
    /// stays blocked in `.loading` (never `.signedOut`) and `reconcileSessionItem()` retries.
    var pendingFolderEraseUnreadable = false
    /// True when checking local store/attachments/photo presence failed at boot: folder state is
    /// unknown, so boot stays blocked in `.loading` (never `.signedOut` or ownerless erase) and
    /// `reconcileSessionItem()` retries (round 12, A5).
    var localFilesUnreadable = false
    /// True when reading `signouts.json` or Keychain `.signOutToken` ids failed while checking
    /// whether a booted session is an interrupted Sign Out: store open and resume wait until the
    /// pending sign-out state can be read (round 12, A8).
    var pendingSignOutsUnreadable = false
    /// Owner `(accountID, tokenID)` of a remembered explicit Sign Out intent that could not finish
    /// yet (boot ownership or pending-sign-out reconciliation unresolved, or a `history_out` read
    /// failure): stored durably in `pending-signout-intent` and cleared only after durable removal
    /// succeeds (round 6, Q2/Q3; round 14, B1).
    var cachedPendingSignOutIntent: PendingSignOutIntent? = nil
    /// In-memory mirror of `pending-signout-intent` when there is no folder (tests).
    var memoryPendingSignOutIntent: PendingSignOutIntent? = nil
    /// True when a durable removal of `pending-signout-intent` failed and must be retried on the
    /// next activation or launch reconcile without acting on the stale marker for any session (B1).
    var pendingSignOutIntentClearOwed = false
    /// Monotonic counter incremented whenever `clearPendingSignOutIntent()` runs, so a suspended
    /// Sign Out attempt never re-arms an intent that was cleared meanwhile (round 14, B2).
    var pendingSignOutIntentClears: UInt64 = 0
    /// True when reading or decoding `pending-signout-intent` failed at boot: fail closed in
    /// `.loading` and retry in `reconcileSessionItem()`.
    var pendingSignOutIntentUnreadable = false
    /// Outstanding shared-session invalidation steps owed after a remembered Sign Out or erase
    /// (round 16, item 4). Retried at every activation and launch until all parts succeed.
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
    /// Active foreground Sign Out retry flushes (`flushBeforeSignOut`) currently within their wait
    /// window so only live retry flushes pass the API token fence (round 16, item 6).
    var activeSignOutRetryFlushes: Set<UUID> = []
    /// Most recent `flushBeforeSignOut` task, kept so tests can await its completion deterministically.
    var signOutFlushTask: Task<Void, Never>?
    /// Tests: `publishInitialState` calls currently running. // test seam
    var initialStatePublicationsUnderWay = 0 // test seam
    /// In-flight completion task for a remembered Sign Out intent so concurrent retries share one
    /// pass without re-entering `reconcileSessionItem()`.
    var pendingSignOutIntentTask: Task<Void, Never>?
    /// In-flight `reconcileSessionItem` task so concurrent callers share one reconciliation pass.
    var reconcileTask: Task<Void, Never>?
    /// The `(account, sessionKey)` last erased by a `deleteAccountKey: true` erase, so
    /// `deleteAccount()`'s `catch` only treats an out-of-band erasure as its own when it erased
    /// the exact session that asked (F1).
    var lastDeletedSession: (account: ID16, key: SessionKey)?
    /// Pending sign-out token ids currently being signed out on the server, so concurrent passes
    /// never sign out the same token twice.
    var signingOutIDs: Set<ID16> = []
    /// FIFO gate serializing local lifecycle transitions on this engine (`AccountLifecycle`).
    let lifecycleGateID = UUID()
    var lifecycleGateHeld = false
    var lifecycleGateWaiters: [CheckedContinuation<Void, Never>] = []
    /// `forget-joined-key` where there is no folder to keep it in (tests).
    var joinedToForgetInMemory: Set<String> = []
    /// Recoverable ledger filenames whose deterministic parse failure (`LedgerParseError.damaged`)
    /// has already been counted during this boot, so each file advances its persisted count at
    /// most once per boot.
    var ledgerDamageCountedThisBoot: Set<String> = []
    /// True once reading `ledger-damage-count.json` returned `.unreadable` during this boot;
    /// prohibits advancing, resetting, or rewriting any count for the remainder of this boot.
    var ledgerDamageCountUnreadableThisBoot = false
    /// A sign-out's leftovers (`SignOutLeftovers`) by id, when there is no folder (tests).
    var memoryLeftovers: [String: Data] = [:]
    /// Per-account sealed history/forgets kept for the account's next bound session (`later-<hex>.json`)
    /// when there is no folder (tests).
    var memoryLaterLeftovers: [String: Data] = [:]
    /// Live-session leftovers flush in progress, so at most one pass runs at a time.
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
    /// Test seam: runs in `syncBlocks` after its sync ended, before the caller gets the answer.
    var blocksSyncAfterWait: (@Sendable () async -> Void)?
    func setBlocksSyncAfterWait(_ work: (@Sendable () async -> Void)?) { blocksSyncAfterWait = work }
    /// A block list sync that could not finish (the network, a failed read or write): it goes
    /// again at the next connect, and after a rest when this phone's storage failed
    /// (`blocksRetry`, one at a time), until one finishes. Kept in the session file, not the
    /// store, so a relaunch keeps it even when the store's reads were failing.
    var blocksSyncOwed: Bool {
        get { scope?.stored?.blocksSyncOwed == true }
        set {
            // Written again while the file does not hold it yet: storage that failed the store
            // may fail the session file too.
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
    /// The pass over pending sign-outs in progress: passes run one after another, and an
    /// enrollment waits for it (a reinstall's old entry must read as signed out first).
    var signOutTask: Task<Void, Never>?
    /// The server side of the last Sign Out, which runs after the erase.
    var leavingTask: Task<Void, Never>?
    var prekeyUpkeep: Bool {
        get { scope?.prekeyUpkeep ?? false }
        set { scope?.prekeyUpkeep = newValue }
        _modify {
            if let s = scope { yield &s.prekeyUpkeep } else { var scratch = false; yield &scratch }
        }
    }
    /// "Sign in again" that reached another account: held until the person confirms (M10),
    /// bound to the `SessionKey` that initiated the sign-in (A7) and uniquely identified so each
    /// pending switch can be claimed at most once before any suspension (C4/A2).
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
    /// `PendingSwitch.id`s currently claimed by an in-flight `confirmAccountSwitch()`, and
    /// whether a racing `cancelAccountSwitch()` arrived while adoption was in progress (C4/A2).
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
    /// This phone passed the day from which an accept needs proof (`acceptNeedsProof`): never
    /// false again after, for any account on it. `Read`: its file was looked for; `Kept`: it is written.
    var acceptLatched = false
    var acceptLatchRead = false
    var acceptLatchKept = false
    /// `FixedChoices.messagesAcceptProofRequiredFromMs`; tests move it.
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
    /// The reads' client (no account), made on the first read.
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
    var commentLateScanRunning: Bool {
        get { scope?.commentLateScanRunning ?? false }
        set { scope?.commentLateScanRunning = newValue }
        _modify {
            if let s = scope { yield &s.commentLateScanRunning } else { var scratch = false; yield &scratch }
        }
    }
    var commentLateScanAgain: Bool {
        get { scope?.commentLateScanAgain ?? false }
        set { scope?.commentLateScanAgain = newValue }
        _modify {
            if let s = scope { yield &s.commentLateScanAgain } else { var scratch = false; yield &scratch }
        }
    }
    /// Tests: runs inside each take-back pass once it has read the cards, before any unsend.
    var commentTakeBackAfterRead: (@Sendable () async -> Void)?
    func setCommentTakeBackAfterRead(_ work: (@Sendable () async -> Void)?) { commentTakeBackAfterRead = work }
    var commentUpkeepRunning: Bool {
        get { scope?.commentUpkeepRunning ?? false }
        set { scope?.commentUpkeepRunning = newValue }
        _modify {
            if let s = scope { yield &s.commentUpkeepRunning } else { var scratch = false; yield &scratch }
        }
    }
    /// Tests run something between a post's answer and its cards' enqueue (a Clear, a Delete).
    var commentMentionBeforeEnqueue: (@Sendable () async -> Void)?
    func setCommentMentionBeforeEnqueue(_ work: (@Sendable () async -> Void)?) { commentMentionBeforeEnqueue = work }
    /// Tests run something between a post's reservations and its request (a switch of account).
    var commentMentionAfterFreeze: (@Sendable () async -> Void)?
    func setCommentMentionAfterFreeze(_ work: (@Sendable () async -> Void)?) { commentMentionAfterFreeze = work }

    struct Listeners: Sendable {
        var events: [UUID: AsyncStream<MessagesBackendEvent>.Continuation] = [:]
        var quarantine: [UUID: AsyncStream<Bool>.Continuation] = [:]
        var scans: [UUID: AsyncStream<CodeScan>.Continuation] = [:]
        /// Told the account id of each person who accepts this account's request, live.
        var accepts: [UUID: AsyncStream<String>.Continuation] = [:]
    }

    nonisolated let listeners = Mutex(Listeners())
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
        api = MessagesAPI(
            baseURL: config.baseURL ?? config.server.apiBaseURL,
            clientHeader: config.clientHeader,
            transport: config.transport,
            serverTime: config.serverTime,
            refusesToken: {
                let engine = engineBox.ref.withLock { $0.engine }
                guard let engine else { return true }
                return await engine.refusesAuthenticatedRequest()
            }
        )
        countdownEffectsStore = CountdownAccountEffectsStore(storeDirectory: config.directory)
        countdownIntakeJournal = config.countdownJournalDirectory.map { CountdownIntakeJournal(directory: $0) }
        current = AccountSession(key: SessionKey(engine: id, generation: 0))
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
        // Initial subscriber publication goes through the session admission gate: while
        // quarantined for a remembered Sign Out, emit only the in-progress `.loading` face
        // with zero account metadata, zero previews/lists, and no trust snapshot (round 15, item 2).
        let published = await withSession(orElse: false) {
            // Pending Deletes before the account: no comment screen reads a thread without them.
            let deleting = await commentsDeletingForSubscriber()
            // Re-check bound session and quarantine right after suspension before yielding any
            // account-bearing event (round 16, item 5).
            guard let s = scope, s.live, !refusesAuthenticatedRequest() else { return false }
            if let deleting { continuation.yield(.commentsDeleting(deleting)) }
            // A restored account is ready before its first event: the help log opens (Codex r30).
            if accountState.isReady { teamLogGate?.admit() }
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
        // A chat changed (an unsend or a delete among the reasons): the pins of messages gone
        // leave the account's at once (chat-gallery design §6.3; review round 4).
        if case .messagesChanged = event {
            // One drain at a time; a change during it runs one more (review round 5).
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

    /// Tests only: counts of registered listener continuations.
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
        if value != .connected { clearTypingIn() }
    }

    // MARK: Session file and boot

    private var sessionURL: URL? { config.directory?.appending(path: "session.json") }
    /// Tests without a folder keep the session here.
    private var memorySession: Data?

    /// Writes the session to disk for the live bound session; never deletes. False when retired
    /// or when the write failed: a caller that must not go on before the session is on disk (a
    /// session's end, before its token goes) checks it.
    @discardableResult
    func saveSession() -> Bool {
        guard let s = scope else { return false }
        guard let session = s.stored else { return true }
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

    /// Removes `session.json` and clears `memorySession` only when `current.key == expected`.
    /// Attempts removal directly (only a missing-file error counts as already removed) and
    /// verifies absence through `FileRead.stat` (design §5 [r1], §13 [r30], round 12).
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

    /// `PlainTeam`: the help chat's log on this phone (design §10.1) goes with the account.
    static let storeFileNames = ["messages.sqlite", "messages.sqlite-wal", "messages.sqlite-shm", "Attachments", "PlainTeam"]

    /// Result of reading `session.json`, distinguishing verified absence from read/decode failure
    /// so unreadable ownership evidence is never treated as ownerless local files (R4-C1/A1).
    enum SessionFileRead: Equatable {
        case absent
        case loaded(StoredSession)
        case unreadable
    }

    static func isNoSuchFile(_ error: any Error) -> Bool {
        FileRead.isNoSuchFile(error)
    }

    /// Reads and decodes `session.json` (or `memorySession` when there is no folder), returning
    /// `.absent` only on verified non-existence (ENOENT / `NSFileReadNoSuchFileError`).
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

    /// Inspects Messages' folder for `session.json`, store files (`messages.sqlite`, sidecars,
    /// `Attachments`), and `profile-photo.jpg` via `FileRead.stat` so `AccountLifecycle.owed` and
    /// `.erase` verify complete folder absence and fail closed on unreadable paths
    /// (design §13 [r30, r31], A5, R4-C1/A1, round 12).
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
            // Unreadable or undecodable `session.json` is never treated as verified absent.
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

    /// Reads the session, the token and the keys. No network, no database unless signed in and
    /// enrolled. Runs once, on the first subscriber (never at launch: the service is made after
    /// the first frame).
    func boot() async {
        // Fast path only after boot has COMPLETED (store open and session reconciliation finished),
        // never while `bootOnce()` is still in progress (A6).
        guard !bootCompleted else { return }
        // A second caller waits for the boot in progress (its store opening), never returns
        // before it: a background launch's first call may be a notification's reply or a send.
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
            // Exact legacy 1-byte marker `Data([1])` has no owner: remove it with no other action
            // (B1), never binding it to the current session (round 15, item 4).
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
            // Treat ownerless Messages files (profile-photo.jpg, store, attachments with verified
            // absent session file) as an owed folder erase at boot so adoption and store open
            // verify clearance (C4/A4, R4-C1/A1). If presence checks fail, keep state unknown
            // rather than classifying as ownerless or clear (round 12, A5).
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
            // Unknown ownership: never classify as ownerless or plan an erase; block store open
            // and adoption while `reconcileSessionItem()` retries reading `session.json`.
            current.stored = nil
            sessionFileUnreadable = true
        }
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

    /// Reads `session.json` (when previously unreadable) and Keychain `.session`, reconciling them
    /// with the loaded session (design §7 F2, R4-C1/A1).
    /// Used by `bootOnce`, `setActive(true)`, `backgroundRefresh`, and before lifecycle admission.
    /// A read failure leaves `token` nil and marks `sessionFileUnreadable` / `sessionItemUnreadable`
    /// without marking `session.invalid`, planning an erase, or dropping the join checkpoint; a
    /// later successful read clears it and runs the same post-read checks as boot (pending sign-out,
    /// invalid-session recovery, store open).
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
        // A joined key noted to go (a sign-out the app stopped in, or one that met a locked
        // phone) goes now.
        forgetNotedJoinedKeys()
        // A session whose account is already a pending deletion awaiting local erasure or whose
        // folder erase is still owed awaits clearance: never treat it as live or "Sign in again"
        // (design §13 [r30, r31], C6/A5, C5).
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
        // Read apart from a failure: only a token that is surely gone says the session is over.
        let read = Result { try config.secrets.readThreeWay(.session).valueOrAbsent() }
        switch read {
        case .failure:
            if current.stored != nil { sessionItemUnreadable = true }
        case .success:
            sessionItemUnreadable = false
        }
        // The launch's sweep (reset-extra-inventory.md): whatever an older build left where the
        // steps below and later may destroy it is in the vault first. A failure is tried again
        // by each of those steps, which destroy nothing without it.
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
            // Keychain could not be read: standing is unknown, not ended (F2). Keep `token` nil
            // without marking `session.invalid` or dropping the join checkpoint.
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
            // A Sign Out keeps its token as pending before it erases anything: a session whose token
            // is pending was being signed out when the app stopped, so the erase finishes now.
            if signingOut {
                // An erase the vault cannot back yet (or whose folder-erase marker could not be
                // written) erases nothing (review rx-code16, C4/A4): the session counts as ended,
                // so its token is never used again, and the next start, sign-in or Sign Out finishes.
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
                // A session whose token is gone though nothing marked its end (an erase that could
                // not delete the session's file): its scan's checkpoint goes with it, so a key a scan
                // brought never serves a later sign-in on its word (review adv24).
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
            // Remove any stale Sign Out intent belonging to another account or retired session (or
            // an earlier failed removal) with no other action on the current session (round 14, B1).
            if pendingSignOutIntentClearOwed
                || (cachedPendingSignOutIntent != nil && !pendingSignOutIntentMatchesCurrent)
            {
                _ = clearPendingSignOutIntent()
            }
            // Quarantined for a remembered Sign Out: invalidate extension access and clear subscriber
            // state immediately, and do NOT open the store or publish signed-in state here; only
            // foreground activation's Sign Out retry opens the store under `signOutRetry` (round 15, item 2).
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

    /// Opens the store of an enrolled device and checks that it belongs to the keys in the
    /// Keychain (storage S11 "At every open"). A store without its keys cannot be used: the
    /// device enrolls again as a new device.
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
            // Transient Keychain read failure: standing is unknown, not missing. Do not mark
            // unenrolled or re-enroll; block open and retry on the next start/activation.
            Self.logFailure("messages.deviceKey", error)
            deviceKeyUnreadable = true
            return
        }
        guard let key else {
            storeOpenUnreadable = false
            current.stored?.enrolled = false
            return
        }
        var opened: MessagesStore?
        do {
            let raw = try openStore(expectedAccount: account)
            opened = raw
            current.provisionalStores.append(raw)
            let row = try await raw.read { db in
                try Row.fetchOne(db, sql: "SELECT account_id, device_key_hash FROM account WHERE id = 1")
                    .map { (accountID: $0["account_id"] as String?, keyHash: $0["device_key_hash"] as Data?) }
            }
            guard current.key == bootKey, current.live else { return }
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
                // Ensure `.countdownTagKey` exists for already-enrolled installs regardless of Live
                // Activities settings so notification decoration always has a tag once unlocked (F5).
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
        } catch {
            if let raw = opened, current.key == bootKey, current.live {
                current.provisionalStores.removeAll { $0 === raw }
                raw.close()
            }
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

    /// Closes provisional stores opened during boot, removes mismatched store files and marks the
    /// session unenrolled (design §13 [r34]). Only runs when `current.key == expected` and live.
    func rejectMismatchedStore(expected: SessionKey) async {
        await withLifecycleGateSync {
            guard current.key == expected, current.live else { return }
            let provisional = current.provisionalStores
            current.provisionalStores = []
            for opened in provisional { opened.close() }
            _ = removeStoreFiles(expected: expected)
            storeOpenUnreadable = false
            current.stored?.enrolled = false
            Self.$bound.withValue(expected) { saveSession() }
        }
    }

    func openStore(expectedAccount: ID16? = nil) throws -> MessagesStore {
        // Refuse to open any store in this folder while an account's local erase is still owed
        // (design §7 F5, §13 [r31], C6/A5).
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
        // Independently reject a database whose `account` row belongs to another account (C6/A5).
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

    /// The store's database is on disk (open or not); fails closed (`true`) when unreadable.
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
            // A sign-out the server never heard of, then the start's owed clean-up and ended-token
            // status checks (review M15, N15, auth §7.8), run in order so the pending retry and
            // status checks never race on the same token.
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
                // The gallery's addresses, a batch at a time while Plain is in front: a chat's first
                // Links tab then has little left to read (chat-gallery design §4.1).
                Task(priority: .background) { await self.findGalleryLinksInBackground() }
                // Where packages were mentioned, the same way (tracking-codes §8.2).
                Task(priority: .background) { await self.findPackageMentionsInBackground() }
                Task(priority: .background) { await self.dropGonePins() }
                await resume()
                // Back from the background with a conversation still on screen: what came meanwhile
                // is read, and its signal runs again.
                // One may leave, or Plain go again, while another is read.
                for visible in visibleConversations where active && visibleConversations.contains(visible) {
                    await markRead(conversationID: visible.uuidString)
                }
                startVisibleSignal()
                // What iOS cut short while Plain was away goes on now, not at the ladder's next step.
                kickTransfers()
                await syncOpenChatLoads()
            }
        } else {
            timesLeft += 1
            await withSession(orElse: ()) {
                await syncOpenChatLoads()
                // Before the stream goes: "stopped" to whoever sees this account typing.
                await stopAllTyping()
                streamTask?.cancel()
                streamTask = nil
                visibleTask?.cancel()
                visibleTask = nil
                setConnection(.offline)
                // Nothing waits in the background: card pictures wait for the next connect.
                pauseCardImageRetries()
            }
            disarmServerTimeObserverForOutbox()
            cancelCountdownInFlightResetRetry(clearObligation: false)
            cancelCountdownHoldRetry(resetAttempts: false)
        }
    }

    var hasUnreadableBootState: Bool {
        sessionFileUnreadable || deviceKeyUnreadable || storeOpenUnreadable
            || pendingDeletesUnreadable || pendingFolderEraseUnreadable || localFilesUnreadable
            || pendingSignOutsUnreadable || pendingSignOutIntentUnreadable
    }

    /// Pre-store boot ownership and pending-sign-out readability state: excludes `deviceKeyUnreadable`
    /// and `storeOpenUnreadable` so the foreground Sign Out retry can re-attempt `openEnrolledStore()`
    /// under `signOutRetry` before evaluating the full readable-state predicate (round 16, item 1).
    var hasUnresolvedSignOutPreStoreState: Bool {
        sessionFileUnreadable || sessionItemUnreadable || pendingDeletesUnreadable
            || pendingFolderEraseUnreadable || localFilesUnreadable
            || pendingSignOutsUnreadable || pendingSignOutIntentUnreadable
    }

    /// True while boot ownership (session file, token, store/device key, markers) or pending
    /// sign-out reconciliation is unresolved, so explicit Sign Out must defer rather than proceed
    /// with `held == nil` or skip leftovers (round 6, Q2).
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
        guard s.live else { return }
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

    /// 401 `session_invalid`, 426 and a ban change the account state, whichever call met them
    /// (api §14). `used` is the token the failed call carried, when the caller knows it: an
    /// answer for a session this device no longer holds says nothing about the current one (a
    /// late error for an old sign-in never ends a new one).
    /// `asksRule` false: the refusal answered the status call itself, which is not asked again
    /// from here (review 127-1: a server refusing every status call would be asked without end).
    func handleSessionError(_ error: any Error, token used: String? = nil, asksRule: Bool = true) {
        guard let error = error as? APIError, let code = error.code else { return }
        if code == "upgrade_required" {
            // Kept: later events must not flip the screen back (account minors).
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
        // Only "this build is too old" holds whatever session the call carried.
        // Without a token in memory (signed out, already ended, or `.session` unreadable at boot),
        // no authenticated request for this session could have received a server refusal (A4).
        guard let s = scope, let currentToken = s.token else { return }
        if let used, used != currentToken { return }
        switch code {
        case "session_invalid":
            guard s.stored != nil, s.stored?.invalid != true else { return }
            let reason = Self.endReason(error)
            // A scan-joined phone forgets its joined key on any session end (design §6, §13 [r22]),
            // synchronously before any further work or token removal.
            revokeJoinedKey(reason: reason)
            if reason == .accountDeleted {
                // Deleted from another device (or this one's answer was lost): everything this
                // device holds for the account goes, the account key too (review M14).
                // At once, with no suspension: exactly the account this answer was about.
                let deleting = s.deletingAccount
                if let account = s.stored.flatMap({ ID16(uuidString: $0.accountID) }) {
                    let askedGeneration = Int(truncatingIfNeeded: s.key.generation)
                    let deleteNotice: MessagesSessionEnd? = deleting ? nil : .accountDeleted
                    let deleteEvent: AccountLifecycle.Event = .deleteAccount(account: account, askedGeneration: askedGeneration)
                    let outcome = MessagesEngine.$bound.withValue(nil) {
                        runLifecycleSyncResult(deleteEvent, notice: deleteNotice)
                    }
                    if outcome.lockTimedOut {
                        // `.recordPendingDelete` is already durable on disk; retry cooperatively
                        // via the async lock path so account deletion is never dropped on transient
                        // countdown lock contention (and next `.start` also finishes it if killed).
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
            // This device's own copy of the key (key-recovery-design §7.3): a replacement elsewhere
            // made it worthless, and it goes on the server's word (Start Fresh needs only a
            // session). A key nothing has settled (made here, iCloud Keychain without it) may be
            // the account's only copy: it stays, as at every end of a session (`eraseLocalNow`).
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
                // Same account, same store: its pins keep their order (Codex, pin clock r1).
                new.lastGalleryPinMs = old.lastGalleryPinMs
            }
            Self.$bound.withValue(ended.key) {
                stopLoops()
                emitAccount()
            }
            notifyCountdownSignOut(accountTag: signOutTag)
        case "account_banned":
            // A fact newer than any status ask under way, each time the server says it: their
            // answers say nothing now.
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

    /// Throwing three-way variant of `holder(for:)`: throws when `.session` is unreadable
    /// (`sessionItemUnreadable` or `SecretRead` `.unreadable`), so `.recordAnswer` aborts/defers
    /// rather than classifying ownership with `item: nil`.
    func readHolder(for raw: Data) throws -> ResetProofVault.Holder {
        if sessionItemUnreadable {
            throw SecretStoreError.keychain(-25308)
        }
        let item = try config.secrets.readThreeWay(.session).valueOrAbsent()
        return Self.holder(for: raw, session: session, item: item)
    }

    /// What this phone's files say of `raw` (`ResetProofVault.Holder`). // test-only
    func holder(for raw: Data) -> ResetProofVault.Holder {
        Self.holder(for: raw, session: session, item: try? config.secrets.readThreeWay(.session).valueOrAbsent())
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
        cancelCountdownHoldRetry(resetAttempts: token == nil)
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
        guard let s = scope, let token = s.token else { throw .noLocalToken }
        do { return try await body(token) } catch {
            // An answer for a session this device no longer holds says nothing about the
            // current one: it is reported as no answer.
            guard s.live, s.token == token else { throw .transport }
            handleSessionError(error, token: token)
            throw error
        }
    }

    /// Hands only session-ending / account-wide `APIError` refusals (`session_invalid`, 401,
    /// `account_banned`, `upgrade_required`) from a best-effort authenticated call to
    /// `handleSessionError`, bound to the session that sent the request. All other errors are
    /// ignored (hole 1, C4).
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

    /// Runs one best-effort authenticated call bound to the current live session: returns nil on
    /// any error while still routing `session_invalid` / 401 / `account_banned` / `upgrade_required`
    /// answers to `handleSessionError` for the session that sent the request (hole 1, C4).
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

    /// Any session's token, bound to this device or not, banned too: the routes that take one
    /// (Notices, `NeedBanOK`) answer every session of the account. A 401 ends the session here as
    /// for every call; nothing else does. A transport error comes back as it is, so the caller
    /// tells no connection (offline) from a timeout on a working one (try again).
    nonisolated func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let (key, token) = await anySessionToken() else { throw MessagesError.notSignedIn }
        return try await Self.$bound.withValue(key) {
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
            // A request bound to a session (comment mentions' post) is signed only as that session,
            // including when no store exists or after a same-store session replacement (M2).
            if let requiredKey = CommentRequestAccount.sessionKey, s.key != requiredKey { return nil }
            if let bound = CommentRequestAccount.store, s.store.map({ ObjectIdentifier($0.base) }) != bound { return nil }
            return (key, token)
        }
    }

    private func isSessionLive(_ key: SessionKey) -> Bool {
        current.key == key && current.live && !refusesAuthenticatedRequest()
    }
}

/// Where a round of `publishAll` is (its test hook).
enum PublishStage: Sendable { case beforeRead, afterRead }

/// Which initial read of an outgoing send or store path is running (its test hook).
enum SendReadStage: Sendable { case conversation, draft, store }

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
