import Foundation
import MessagesCore
import PlainSQLite

// Account-scoped SQLite store for countdown L3b local-order actions, suppression cuts, chat leave
// counters, per-account read watermarks, and G12 retention (build/l3b-design-plan.md §3.1, §4,
// §5.4; lead rulings Q3, Q6–Q8). Every async entry point runs on `MessagesStore`'s background
// queues (never the main thread) and writes zero log lines (V5).

/// Per-account queue-read watermarks persisted in `countdown_account_meta` (§3.1).
public struct CountdownAccountMeta: Equatable, Hashable, Sendable {
    /// Highest `lc` of a queue read attempt that completed or timed out (`-1` before first read).
    public var readLc: Int64
    /// Highest `lc` of a queue read that reached the head (`-1` before first full read; never
    /// raised by a timed-out or incomplete read).
    public var fullReadLc: Int64

    public init(readLc: Int64 = -1, fullReadLc: Int64 = -1) {
        self.readLc = readLc
        self.fullReadLc = fullReadLc
    }
}

/// Per-conversation leave-cut counters persisted in `countdown_chat_cut` (§3.1, G11).
public struct CountdownChatCutRecord: Equatable, Hashable, Sendable {
    public var conversationServerID: String
    public var leavesSeen: Int
    public var leavesCut: Int

    public init(conversationServerID: String = "", leavesSeen: Int = 0, leavesCut: Int = 0) {
        self.conversationServerID = conversationServerID
        self.leavesSeen = leavesSeen
        self.leavesCut = leavesCut
    }
}

/// Stored row from `countdown_action` with its binary `clientID` and G12 retention timestamps.
public struct CountdownStoredAction: Equatable, Hashable, Sendable {
    public var action: CountdownActionRecord
    public var clientID: ID16
    /// Retention anchor only (sampled server time when available, else wall clock; lead ruling Q7).
    /// Never used as `action.momentServerMs`.
    public var tappedAtMs: UInt64
    /// G12 retention deadline (ms).
    public var expiresAtMs: UInt64
    /// Target envelope identifiers persisted for unread notification taps (`nil` when held).
    public var unreadTarget: CountdownUnreadTarget?

    public init(
        action: CountdownActionRecord = CountdownActionRecord(),
        clientID: ID16 = ID16(hi: 0, lo: 0),
        tappedAtMs: UInt64 = 0,
        expiresAtMs: UInt64 = 0,
        unreadTarget: CountdownUnreadTarget? = nil
    ) {
        self.action = action
        self.clientID = clientID
        self.tappedAtMs = tappedAtMs
        self.expiresAtMs = expiresAtMs
        self.unreadTarget = unreadTarget
    }
}

/// Outbox payload enqueued in the same transaction as a `countdown_action` insert or promotion.
struct CountdownActionOutboxPayload: Sendable {
    var content: OutboxContent
    var conversationRow: Int64
    var messageID: Int64?
    var nowMs: UInt64

    init(content: OutboxContent, conversationRow: Int64, messageID: Int64?, nowMs: UInt64) {
        self.content = content
        self.conversationRow = conversationRow
        self.messageID = messageID
        self.nowMs = nowMs
    }
}

/// Inputs for an atomic, idempotent `CountdownActionStore.drainInsert` transaction (§3.1, §4.2).
struct CountdownDrainInsertRequest: Sendable {
    var accountTag: String
    var action: CountdownActionRecord
    var clientID: ID16
    /// Retention anchor only (sampled server time when available, else wall clock; lead ruling Q7).
    var tappedAtMs: UInt64
    /// End time (server ms) when the countdown is already held locally (`!action.unread`); used to
    /// compute `expires_at_ms = heldEndServerMs + CountdownChoices.heldRetentionMs`.
    var heldEndServerMs: UInt64?
    /// Outbox reaction to enqueue in the same transaction when `!action.unread` and
    /// `action.sentState == .queued`.
    var outbox: CountdownActionOutboxPayload?
    /// Clears `stop_lc`, `stop_mark`, `stop_remove_open`, and `countdown_card_local.stop_end_open`
    /// in lockstep in the same transaction (lead ruling Q8).
    var clearStop: Bool
    /// Marks `countdown_local.row_answered_nothing = 1` in the same transaction.
    var markRowAnsweredNothing: Bool
    /// Target envelope identifiers persisted when `action.unread == true`.
    var unreadTarget: CountdownUnreadTarget?

    init(
        accountTag: String,
        action: CountdownActionRecord,
        clientID: ID16,
        tappedAtMs: UInt64,
        heldEndServerMs: UInt64? = nil,
        outbox: CountdownActionOutboxPayload? = nil,
        clearStop: Bool = false,
        markRowAnsweredNothing: Bool = false,
        unreadTarget: CountdownUnreadTarget? = nil
    ) {
        self.accountTag = accountTag
        self.action = action
        self.clientID = clientID
        self.tappedAtMs = tappedAtMs
        self.heldEndServerMs = heldEndServerMs
        self.outbox = outbox
        self.clearStop = clearStop
        self.markRowAnsweredNothing = markRowAnsweredNothing
        self.unreadTarget = unreadTarget
    }
}

/// Outcome of `CountdownActionStore.drainInsert`.
public struct CountdownDrainInsertResult: Equatable, Hashable, Sendable {
    /// True when the action row was inserted; false on replay of an existing `(account_tag, lc)`
    /// or `(account_tag, client_id)`.
    public var inserted: Bool
    /// True when a new outbox row was enqueued in the same transaction.
    public var enqueuedOutbox: Bool

    public init(inserted: Bool = false, enqueuedOutbox: Bool = false) {
        self.inserted = inserted
        self.enqueuedOutbox = enqueuedOutbox
    }
}

/// Outcome of `CountdownActionStore.promoteUnreadActions`.
public struct CountdownPromotionResult: Equatable, Hashable, Sendable {
    public var promotedLcs: [Int64]
    public var ignoredLcs: [Int64]
    public var enqueuedLcs: [Int64]
    public var clearStop: Bool

    public init(
        promotedLcs: [Int64] = [],
        ignoredLcs: [Int64] = [],
        enqueuedLcs: [Int64] = [],
        clearStop: Bool = false
    ) {
        self.promotedLcs = promotedLcs
        self.ignoredLcs = ignoredLcs
        self.enqueuedLcs = enqueuedLcs
        self.clearStop = clearStop
    }
}

/// Counts of rows pruned or refreshed during a G12 retention sweep.
public struct CountdownRetentionResult: Equatable, Hashable, Sendable {
    public var prunedUnreadActions: Int
    public var prunedHeldActions: Int
    public var prunedCuts: Int
    public var clearedStops: Int
    public var refreshedProvisionalCuts: Int

    public var didMutate: Bool {
        prunedUnreadActions > 0
            || prunedHeldActions > 0
            || prunedCuts > 0
            || clearedStops > 0
            || refreshedProvisionalCuts > 0
    }

    public init(
        prunedUnreadActions: Int = 0,
        prunedHeldActions: Int = 0,
        prunedCuts: Int = 0,
        clearedStops: Int = 0,
        refreshedProvisionalCuts: Int = 0
    ) {
        self.prunedUnreadActions = prunedUnreadActions
        self.prunedHeldActions = prunedHeldActions
        self.prunedCuts = prunedCuts
        self.clearedStops = clearedStops
        self.refreshedProvisionalCuts = refreshedProvisionalCuts
    }
}

enum CountdownActionStore {
    // MARK: Retention Deadlines (G12)

    nonisolated static func unreadAndCutExpiresAtMs(from baseMs: UInt64) -> UInt64 {
        let (sum, overflow) = baseMs.addingReportingOverflow(CountdownChoices.unreadAndCutRetentionMs)
        return overflow ? UInt64.max : sum
    }

    nonisolated static func heldExpiresAtMs(endServerMs: UInt64) -> UInt64 {
        let (sum, overflow) = endServerMs.addingReportingOverflow(CountdownChoices.heldRetentionMs)
        return overflow ? UInt64.max : sum
    }

    // MARK: Column Encodings

    private nonisolated static func encodeAnswer(_ answer: CountdownJournalAnswer) -> Int64 {
        switch answer {
        case .none: 0
        case .going: 1
        case .late: 2
        case .out: 3
        }
    }

    private nonisolated static func decodeAnswer(_ raw: Int64) -> CountdownJournalAnswer {
        switch raw {
        case 1: .going
        case 2: .late
        case 3: .out
        default: .none
        }
    }

    private nonisolated static func encodeSentState(_ state: CountdownActionSentState) -> (raw: Int64, seq: Int64?) {
        switch state {
        case .queued: (0, nil)
        case .inFlight: (1, nil)
        case .sent(let seq): (2, seq > 0 ? Int64(clamping: seq) : nil)
        case .refused: (3, nil)
        case .dropped: (4, nil)
        case .ignored: (5, nil)
        }
    }

    private nonisolated static func decodeSentState(_ raw: Int64, seq: Int64?) -> CountdownActionSentState {
        switch raw {
        case 0: .queued
        case 1: .inFlight
        case 2: .sent(seq: UInt64(max(0, seq ?? 0)))
        case 3: .refused
        case 4: .dropped
        case 5: .ignored
        default: .ignored
        }
    }

    private nonisolated static func decodeStoredAction(from row: Row) -> CountdownStoredAction? {
        guard let clientID = ID16(blob: row["client_id"] as Data) else { return nil }
        let lc: Int64 = row["lc"]
        let key: String = row["key"]
        let value = decodeAnswer(row["value"] as Int64)
        let momentServerMs = (row["moment_ms"] as Int64?).map { UInt64(max(0, $0)) }
        let tappedAtMs = UInt64(max(0, row["tapped_at_ms"] as Int64))
        let sentState = decodeSentState(row["sent_state"] as Int64, seq: row["sent_seq"] as Int64?)
        let postEnd = (row["post_end"] as Int64) != 0
        let unread = (row["unread"] as Int64) != 0
        let fromRow = (row["from_row"] as Int64) != 0
        let expiresAtMs = UInt64(max(0, row["expires_at_ms"] as Int64))
        let targetConv = row["target_conversation_id"] as String?
        let targetSender = row["target_sender"] as String?
        let targetClient = row["target_client_id"] as String?
        let unreadTarget: CountdownUnreadTarget? = if let targetConv, let targetSender, let targetClient,
            !targetConv.isEmpty, !targetSender.isEmpty, !targetClient.isEmpty
        {
            CountdownUnreadTarget(
                conversationServerID: targetConv,
                targetClientID: targetClient,
                targetSenderAccountID: targetSender
            )
        } else {
            nil
        }
        let record = CountdownActionRecord(
            lc: lc,
            key: key,
            clientID: clientID.uuidString,
            value: value,
            momentServerMs: momentServerMs,
            sentState: sentState,
            postEnd: postEnd,
            unread: unread,
            fromRow: fromRow
        )
        return CountdownStoredAction(
            action: record,
            clientID: clientID,
            tappedAtMs: tappedAtMs,
            expiresAtMs: expiresAtMs,
            unreadTarget: unreadTarget
        )
    }

    // MARK: Drain Insert (Atomic & Idempotent by (account_tag, lc) and (account_tag, client_id))

    /// Inserts a drained action row and (when valid & held) enqueues its outbox item in the caller's
    /// transaction. Idempotent on replay by both `(account_tag, lc)` and `(account_tag, client_id)`
    /// so a crash between SQLite commit and journal trim never enqueues or sends twice.
    @discardableResult
    nonisolated static func drainInsert(
        _ request: CountdownDrainInsertRequest,
        in db: Database
    ) throws -> CountdownDrainInsertResult {
        guard !request.accountTag.isEmpty, !request.action.key.isEmpty else {
            return CountdownDrainInsertResult()
        }
        let sent = encodeSentState(request.action.sentState)
        let expiresAtMs: UInt64 = if request.action.unread {
            unreadAndCutExpiresAtMs(from: request.tappedAtMs)
        } else if let heldEnd = request.heldEndServerMs {
            heldExpiresAtMs(endServerMs: heldEnd)
        } else {
            unreadAndCutExpiresAtMs(from: request.tappedAtMs)
        }
        try db.execute(
            sql: """
                INSERT OR IGNORE INTO countdown_action (
                  account_tag, lc, key, client_id, value, moment_ms, tapped_at_ms,
                  sent_state, sent_seq, post_end, unread, from_row, expires_at_ms,
                  target_conversation_id, target_sender, target_client_id
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                request.accountTag,
                request.action.lc,
                request.action.key,
                request.clientID.bytes,
                encodeAnswer(request.action.value),
                request.action.momentServerMs.map { Int64(clamping: $0) },
                Int64(clamping: request.tappedAtMs),
                sent.raw,
                sent.seq,
                request.action.postEnd ? 1 : 0,
                request.action.unread ? 1 : 0,
                request.action.fromRow ? 1 : 0,
                Int64(clamping: expiresAtMs),
                request.unreadTarget?.conversationServerID,
                request.unreadTarget?.targetSenderAccountID,
                request.unreadTarget?.targetClientID,
            ]
        )
        guard db.changesCount > 0 else {
            return CountdownDrainInsertResult(inserted: false, enqueuedOutbox: false)
        }

        var enqueuedOutbox = false
        if !request.action.unread,
           request.action.sentState == .queued,
           let outbox = request.outbox
        {
            try MessagesEngine.enqueue(
                outbox.content,
                kind: .reaction,
                clientID: request.clientID,
                conversationRow: outbox.conversationRow,
                messageID: outbox.messageID,
                nowMs: outbox.nowMs,
                countdownActionLc: request.action.lc,
                in: db
            )
            enqueuedOutbox = db.changesCount > 0
        }

        if request.clearStop {
            try clearStopInLockstep(accountTag: request.accountTag, key: request.action.key, in: db)
        }

        if request.markRowAnsweredNothing {
            try db.execute(
                sql: """
                    INSERT INTO countdown_local (account_tag, key, row_answered_nothing)
                    VALUES (?, ?, 1)
                    ON CONFLICT (account_tag, key) DO UPDATE SET row_answered_nothing = 1
                    """,
                arguments: [request.accountTag, request.action.key]
            )
        }

        return CountdownDrainInsertResult(inserted: true, enqueuedOutbox: enqueuedOutbox)
    }

    @discardableResult
    static func drainInsert(
        _ request: CountdownDrainInsertRequest,
        in store: MessagesStore
    ) async throws -> CountdownDrainInsertResult {
        try await store.write { db in
            try Self.drainInsert(request, in: db)
        }
    }

    // MARK: Action Reads & Delivery State Updates

    /// Adopts legacy `account_tag = ''` migrated actions (backfilled during `"countdown-journal"`
    /// upgrade from L2 pending outbox reactions; F15) onto `accountTag`.
    @discardableResult
    nonisolated static func adoptLegacyActions(to accountTag: String, in db: Database) throws -> Int {
        guard !accountTag.isEmpty else { return 0 }
        guard try db.int("SELECT 1 FROM countdown_action WHERE account_tag = '' LIMIT 1") != nil else {
            return 0
        }
        try db.execute(
            sql: """
                UPDATE OR IGNORE countdown_action
                SET account_tag = ?
                WHERE account_tag = ''
                """,
            arguments: [accountTag]
        )
        let adopted = db.changesCount
        try db.execute(sql: "DELETE FROM countdown_action WHERE account_tag = ''")
        return adopted
    }

    @discardableResult
    static func adoptLegacyActions(to accountTag: String, in store: MessagesStore) async throws -> Int {
        guard !accountTag.isEmpty else { return 0 }
        let hasLegacy = try await store.read { db in
            try db.int("SELECT 1 FROM countdown_action WHERE account_tag = '' LIMIT 1") != nil
        }
        guard hasLegacy else { return 0 }
        return try await store.write { db in
            try Self.adoptLegacyActions(to: accountTag, in: db)
        }
    }

    nonisolated static func readStoredActions(
        accountTag: String,
        key: String,
        in db: Database
    ) throws -> [CountdownStoredAction] {
        guard !accountTag.isEmpty, !key.isEmpty else { return [] }
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT lc, key, client_id, value, moment_ms, tapped_at_ms,
                  sent_state, sent_seq, post_end, unread, from_row, expires_at_ms,
                  target_conversation_id, target_sender, target_client_id
                FROM countdown_action
                WHERE (account_tag = ? OR account_tag = '') AND key = ?
                ORDER BY lc ASC
                """,
            arguments: [accountTag, key]
        )
        return rows.compactMap(decodeStoredAction(from:))
    }

    nonisolated static func readActions(
        accountTag: String,
        key: String,
        in db: Database
    ) throws -> [CountdownActionRecord] {
        try readStoredActions(accountTag: accountTag, key: key, in: db).map(\.action)
    }

    static func readActions(
        accountTag: String,
        key: String,
        from store: MessagesStore
    ) async throws -> [CountdownActionRecord] {
        try await store.read { db in
            try Self.readActions(accountTag: accountTag, key: key, in: db)
        }
    }

    nonisolated static func readAllActions(
        accountTag: String,
        in db: Database
    ) throws -> [String: [CountdownActionRecord]] {
        guard !accountTag.isEmpty else { return [:] }
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT lc, key, client_id, value, moment_ms, tapped_at_ms,
                  sent_state, sent_seq, post_end, unread, from_row, expires_at_ms,
                  target_conversation_id, target_sender, target_client_id
                FROM countdown_action
                WHERE account_tag = ? OR account_tag = ''
                ORDER BY key ASC, lc ASC
                """,
            arguments: [accountTag]
        )
        var byKey: [String: [CountdownActionRecord]] = [:]
        for row in rows {
            guard let stored = decodeStoredAction(from: row) else { continue }
            byKey[stored.action.key, default: []].append(stored.action)
        }
        return byKey
    }

    static func readAllActions(
        accountTag: String,
        from store: MessagesStore
    ) async throws -> [String: [CountdownActionRecord]] {
        try await store.read { db in
            try Self.readAllActions(accountTag: accountTag, in: db)
        }
    }

    nonisolated static func updateSentState(
        accountTag: String,
        lc: Int64,
        sentState: CountdownActionSentState,
        in db: Database
    ) throws {
        guard !accountTag.isEmpty else { return }
        let encoded = encodeSentState(sentState)
        try db.execute(
            sql: """
                UPDATE countdown_action
                SET sent_state = ?, sent_seq = coalesce(?, sent_seq)
                WHERE (account_tag = ? OR account_tag = '') AND lc = ?
                """,
            arguments: [encoded.raw, encoded.seq, accountTag, lc]
        )
    }

    static func updateSentState(
        accountTag: String,
        lc: Int64,
        sentState: CountdownActionSentState,
        in store: MessagesStore
    ) async throws {
        try await store.write { db in
            try Self.updateSentState(accountTag: accountTag, lc: lc, sentState: sentState, in: db)
        }
    }

    nonisolated static func updateSentStateByClientID(
        accountTag: String? = nil,
        clientID: ID16,
        sentState: CountdownActionSentState,
        in db: Database
    ) throws {
        let encoded = encodeSentState(sentState)
        if let accountTag, !accountTag.isEmpty {
            try db.execute(
                sql: """
                    UPDATE countdown_action
                    SET sent_state = ?, sent_seq = coalesce(?, sent_seq)
                    WHERE (account_tag = ? OR account_tag = '') AND client_id = ?
                    """,
                arguments: [encoded.raw, encoded.seq, accountTag, clientID.bytes]
            )
        } else {
            try db.execute(
                sql: """
                    UPDATE countdown_action
                    SET sent_state = ?, sent_seq = coalesce(?, sent_seq)
                    WHERE client_id = ?
                    """,
                arguments: [encoded.raw, encoded.seq, clientID.bytes]
            )
        }
    }

    nonisolated static func readStoredAction(
        accountTag: String,
        lc: Int64,
        in db: Database
    ) throws -> CountdownStoredAction? {
        guard !accountTag.isEmpty else { return nil }
        guard let row = try Row.fetchOne(
            db,
            sql: """
                SELECT lc, key, client_id, value, moment_ms, tapped_at_ms,
                  sent_state, sent_seq, post_end, unread, from_row, expires_at_ms,
                  target_conversation_id, target_sender, target_client_id
                FROM countdown_action
                WHERE (account_tag = ? OR account_tag = '') AND lc = ?
                ORDER BY CASE WHEN account_tag = ? THEN 0 ELSE 1 END
                LIMIT 1
                """,
            arguments: [accountTag, lc, accountTag]
        ) else {
            return nil
        }
        return decodeStoredAction(from: row)
    }

    /// Reads every active countdown action (`sent_state IN (0, 1)`) for `accountTag` in ascending
    /// `lc` order for outbox dispatch gating (`CountdownOrder.nextDispatchableAction`): includes
    /// every `unread = 1` hold-barrier row, every `inFlight` row, and every held `queued` row that
    /// still has a matching row in `outbox`.
    nonisolated static func readActiveActionsForOutbox(
        accountTag: String,
        in db: Database
    ) throws -> [CountdownActionRecord] {
        guard !accountTag.isEmpty else { return [] }
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT ca.lc, ca.key, ca.client_id, ca.value, ca.moment_ms, ca.tapped_at_ms,
                  ca.sent_state, ca.sent_seq, ca.post_end, ca.unread, ca.from_row, ca.expires_at_ms,
                  ca.target_conversation_id, ca.target_sender, ca.target_client_id
                FROM countdown_action ca
                WHERE (ca.account_tag = ? OR ca.account_tag = '') AND ca.sent_state IN (0, 1)
                  AND (ca.unread = 1 OR ca.sent_state = 1 OR EXISTS (
                    SELECT 1 FROM outbox o
                    WHERE o.countdown_action_lc = ca.lc AND o.client_id = ca.client_id
                  ))
                ORDER BY ca.lc ASC
                """,
            arguments: [accountTag]
        )
        return rows.compactMap(decodeStoredAction(from:)).map(\.action)
    }

    /// Moves a held `queued` action to `inFlight` right before posting. Returns `true` when the
    /// row transitioned from `queued` (`0`) to `inFlight` (`1`).
    @discardableResult
    nonisolated static func markInFlight(
        accountTag: String,
        lc: Int64,
        in db: Database
    ) throws -> Bool {
        guard !accountTag.isEmpty else { return false }
        try db.execute(
            sql: """
                UPDATE countdown_action
                SET sent_state = 1
                WHERE (account_tag = ? OR account_tag = '') AND lc = ? AND sent_state = 0 AND unread = 0
                """,
            arguments: [accountTag, lc]
        )
        return db.changesCount > 0
    }

    /// Moves a single `inFlight` action back to `queued` on a retryable or unknown-outcome failure
    /// (never overwriting `.sent`, `.refused`, `.dropped`, or `.ignored`).
    @discardableResult
    nonisolated static func resetActionInFlightToQueued(
        accountTag: String? = nil,
        lc: Int64,
        clientID: ID16,
        in db: Database
    ) throws -> Bool {
        if let accountTag, !accountTag.isEmpty {
            try db.execute(
                sql: """
                    UPDATE countdown_action
                    SET sent_state = 0
                    WHERE (account_tag = ? OR account_tag = '') AND lc = ? AND client_id = ? AND sent_state = 1
                    """,
                arguments: [accountTag, lc, clientID.bytes]
            )
        } else {
            try db.execute(
                sql: """
                    UPDATE countdown_action
                    SET sent_state = 0
                    WHERE lc = ? AND client_id = ? AND sent_state = 1
                    """,
                arguments: [lc, clientID.bytes]
            )
        }
        return db.changesCount > 0
    }

    /// Records `.sent(seq)` when a self-copy lands in `countdown_event` before HTTP 200 settled
    /// the action row (e.g. lost HTTP 200 reply), so the earlier `lc` stops holding later actions
    /// and becomes eligible for G12 retention once settled.
    @discardableResult
    nonisolated static func markSentIfUnsettledByClientID(
        clientID: ID16,
        seq: UInt64,
        in db: Database
    ) throws -> Bool {
        try db.execute(
            sql: """
                UPDATE countdown_action
                SET sent_state = 2, sent_seq = coalesce(sent_seq, ?)
                WHERE client_id = ? AND sent_state IN (0, 1)
                """,
            arguments: [seq > 0 ? Int64(clamping: seq) : nil, clientID.bytes]
        )
        return db.changesCount > 0
    }

    /// Resets any `inFlight` actions back to `queued` on startup so crash-interrupted sends retry.
    @discardableResult
    nonisolated static func resetInFlightToQueued(accountTag: String, in db: Database) throws -> Int {
        guard !accountTag.isEmpty else { return 0 }
        try db.execute(
            sql: "UPDATE countdown_action SET sent_state = 0 WHERE (account_tag = ? OR account_tag = '') AND sent_state = 1",
            arguments: [accountTag]
        )
        return db.changesCount
    }

    /// Raises `expires_at_ms` for held actions of `key` when a countdown is extended (+5 min).
    nonisolated static func extendHeldActionExpiry(
        accountTag: String,
        key: String,
        newEndServerMs: UInt64,
        in db: Database
    ) throws {
        guard !accountTag.isEmpty, !key.isEmpty else { return }
        let deadline = Int64(clamping: heldExpiresAtMs(endServerMs: newEndServerMs))
        try db.execute(
            sql: """
                UPDATE countdown_action
                SET expires_at_ms = max(expires_at_ms, ?)
                WHERE (account_tag = ? OR account_tag = '') AND key = ? AND unread = 0
                """,
            arguments: [deadline, accountTag, key]
        )
    }

    // MARK: Unread Promotion in Ascending lc Order (One Transaction)

    /// Promotes every `unread = 1` action for `(accountTag, key)` in ascending `lc` order inside
    /// the caller's transaction, delegating validity and stop-clearing decisions to
    /// `CountdownOrder.promoteDecision` (lead ruling Q2: invalid promoted actions become `.ignored`,
    /// never `.refused`). Valid queued actions are enqueued into `outbox` in ascending `lc` order.
    @discardableResult
    nonisolated static func promoteUnreadActions(
        accountTag: String,
        key: String,
        answerable: Bool,
        heldEndServerMs: UInt64,
        in db: Database,
        outboxForAction: ((CountdownStoredAction) throws -> CountdownActionOutboxPayload?)? = nil
    ) throws -> CountdownPromotionResult {
        guard !accountTag.isEmpty, !key.isEmpty else { return CountdownPromotionResult() }
        let storedActions = try readStoredActions(accountTag: accountTag, key: key, in: db)
        let records = storedActions.map(\.action)
        let stopLc = try Int64.fetchOne(
            db,
            sql: "SELECT stop_lc FROM countdown_local WHERE account_tag = ? AND key = ?",
            arguments: [accountTag, key]
        )
        guard let decision = CountdownOrder.promoteDecision(
            actions: records,
            foldHeld: true,
            answerable: answerable,
            stopLc: stopLc
        ) else {
            return CountdownPromotionResult()
        }

        let storedByLc = Dictionary(uniqueKeysWithValues: storedActions.map { ($0.action.lc, $0) })
        let ignoredSet = Set(decision.ignoredLcs)
        let newExpiresAt = Int64(clamping: heldExpiresAtMs(endServerMs: heldEndServerMs))
        var enqueuedLcs: [Int64] = []

        // `storedActions` was fetched `ORDER BY lc ASC`, so `decision.promotedLcs` is strictly
        // ascending by `lc`; enqueuing in this order commits outbox rows in ascending `lc` order.
        for lc in decision.promotedLcs {
            if ignoredSet.contains(lc) {
                try db.execute(
                    sql: """
                        UPDATE countdown_action
                        SET unread = 0, sent_state = 5, expires_at_ms = ?
                        WHERE account_tag = ? AND lc = ?
                        """,
                    arguments: [newExpiresAt, accountTag, lc]
                )
            } else {
                try db.execute(
                    sql: """
                        UPDATE countdown_action
                        SET unread = 0, expires_at_ms = ?
                        WHERE account_tag = ? AND lc = ?
                        """,
                    arguments: [newExpiresAt, accountTag, lc]
                )
                if let stored = storedByLc[lc],
                   stored.action.sentState == .queued,
                   let outbox = try outboxForAction?(stored)
                {
                    try MessagesEngine.enqueue(
                        outbox.content,
                        kind: .reaction,
                        clientID: stored.clientID,
                        conversationRow: outbox.conversationRow,
                        messageID: outbox.messageID,
                        nowMs: outbox.nowMs,
                        countdownActionLc: lc,
                        in: db
                    )
                    if db.changesCount > 0 {
                        enqueuedLcs.append(lc)
                    }
                }
            }
        }

        if decision.clearStop {
            try clearStopInLockstep(accountTag: accountTag, key: key, in: db)
        }

        return CountdownPromotionResult(
            promotedLcs: decision.promotedLcs,
            ignoredLcs: decision.ignoredLcs,
            enqueuedLcs: enqueuedLcs,
            clearStop: decision.clearStop
        )
    }

    @discardableResult
    static func promoteUnreadActions(
        accountTag: String,
        key: String,
        answerable: Bool,
        heldEndServerMs: UInt64,
        in store: MessagesStore,
        outboxForAction: (@Sendable (CountdownStoredAction) throws -> CountdownActionOutboxPayload?)? = nil
    ) async throws -> CountdownPromotionResult {
        try await store.write { db in
            try Self.promoteUnreadActions(
                accountTag: accountTag,
                key: key,
                answerable: answerable,
                heldEndServerMs: heldEndServerMs,
                in: db,
                outboxForAction: outboxForAction
            )
        }
    }

    /// Returns every distinct countdown key that currently holds at least one `unread = 1` action
    /// for `accountTag`, ordered deterministically.
    nonisolated static func readPendingUnreadKeys(
        accountTag: String,
        in db: Database
    ) throws -> [String] {
        guard !accountTag.isEmpty else { return [] }
        return try String.fetchAll(
            db,
            sql: """
                SELECT DISTINCT key
                FROM countdown_action
                WHERE account_tag = ? AND unread = 1
                ORDER BY key ASC
                """,
            arguments: [accountTag]
        )
    }

    /// Finds every known countdown key matching `cut` (`key`, `conversationServerID`, or
    /// `senderAccountID`) across `countdown`, `countdown_known`, `countdown_event`, and
    /// `countdown_action`, and upserts `countdown_cut` at `cutLc` for each inside the caller's
    /// transaction. Returns the sorted list of affected keys.
    @discardableResult
    nonisolated static func applyCutToKnownCountdowns(
        accountTag: String,
        cut: CountdownJournalCut,
        cutLc: Int64,
        provisionalAtMs: UInt64? = nil,
        expiresAtMs: UInt64,
        in db: Database
    ) throws -> [String] {
        guard !accountTag.isEmpty else { return [] }
        var keys = Set<String>()
        switch cut.scope {
        case .key:
            if let key = cut.key, !key.isEmpty {
                keys.insert(key)
            }
        case .chat:
            if let convServerIDStr = cut.conversationServerID, !convServerIDStr.isEmpty {
                if let convServerID = ID16(uuidString: convServerIDStr),
                   let convRow = try db.int("SELECT id FROM conversation WHERE server_id = ?", [convServerIDStr])
                {
                    let rows = try Row.fetchAll(
                        db,
                        sql: """
                            SELECT sender_account, client_id FROM countdown WHERE conversation_id = ?
                            UNION
                            SELECT sender_account, client_id FROM countdown_known WHERE conversation_id = ?
                            UNION
                            SELECT target_sender AS sender_account, target_client AS client_id FROM countdown_event WHERE conversation_id = ?
                            """,
                        arguments: [convRow, convRow, convRow]
                    )
                    for row in rows {
                        guard let sender = ID16(uuidString: row["sender_account"] as String),
                              let client = ID16(blob: row["client_id"] as Data)
                        else { continue }
                        keys.insert(CountdownBody.key(conversation: convServerID, sender: sender, clientID: client))
                    }
                }
                let actionKeys = try String.fetchAll(
                    db,
                    sql: """
                        SELECT DISTINCT key
                        FROM countdown_action
                        WHERE account_tag = ? AND target_conversation_id = ?
                        """,
                    arguments: [accountTag, convServerIDStr]
                )
                keys.formUnion(actionKeys)
            }
        case .sender:
            if let senderIDStr = cut.senderAccountID, !senderIDStr.isEmpty {
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT c.server_id, d.sender_account, d.client_id
                        FROM countdown d JOIN conversation c ON c.id = d.conversation_id
                        WHERE d.sender_account = ?
                        UNION
                        SELECT c.server_id, k.sender_account, k.client_id
                        FROM countdown_known k JOIN conversation c ON c.id = k.conversation_id
                        WHERE k.sender_account = ?
                        UNION
                        SELECT c.server_id, e.target_sender AS sender_account, e.target_client AS client_id
                        FROM countdown_event e JOIN conversation c ON c.id = e.conversation_id
                        WHERE e.target_sender = ?
                        """,
                    arguments: [senderIDStr, senderIDStr, senderIDStr]
                )
                for row in rows {
                    guard let convServerID = ID16(uuidString: row["server_id"] as String),
                          let sender = ID16(uuidString: row["sender_account"] as String),
                          let client = ID16(blob: row["client_id"] as Data)
                    else { continue }
                    keys.insert(CountdownBody.key(conversation: convServerID, sender: sender, clientID: client))
                }
                let actionKeys = try String.fetchAll(
                    db,
                    sql: """
                        SELECT DISTINCT key
                        FROM countdown_action
                        WHERE account_tag = ? AND target_sender = ?
                        """,
                    arguments: [accountTag, senderIDStr]
                )
                keys.formUnion(actionKeys)
            }
        }
        let sorted = keys.sorted()
        for key in sorted {
            _ = try upsertCut(
                accountTag: accountTag,
                key: key,
                cutLc: cutLc,
                provisionalAtMs: provisionalAtMs,
                expiresAtMs: expiresAtMs,
                in: db
            )
        }
        return sorted
    }

    // MARK: Account Meta Watermarks (read_lc, full_read_lc)

    nonisolated static func readMeta(accountTag: String, in db: Database) throws -> CountdownAccountMeta {
        guard !accountTag.isEmpty else { return CountdownAccountMeta() }
        guard let row = try Row.fetchOne(
            db,
            sql: "SELECT read_lc, full_read_lc FROM countdown_account_meta WHERE account_tag = ?",
            arguments: [accountTag]
        ) else {
            return CountdownAccountMeta()
        }
        return CountdownAccountMeta(readLc: row["read_lc"], fullReadLc: row["full_read_lc"])
    }

    static func readMeta(accountTag: String, from store: MessagesStore) async throws -> CountdownAccountMeta {
        try await store.read { db in
            try Self.readMeta(accountTag: accountTag, in: db)
        }
    }

    /// Advances `read_lc` monotonically, and advances `full_read_lc` monotonically ONLY when
    /// `reachedHead == true`. A timed-out or incomplete queue read (`reachedHead == false`) raises
    /// `read_lc` only and never raises `full_read_lc` (§4.3).
    @discardableResult
    nonisolated static func recordQueueReadCompletion(
        accountTag: String,
        readLc: Int64,
        reachedHead: Bool,
        in db: Database
    ) throws -> CountdownAccountMeta {
        guard !accountTag.isEmpty else { return CountdownAccountMeta() }
        if reachedHead {
            try db.execute(
                sql: """
                    INSERT INTO countdown_account_meta (account_tag, read_lc, full_read_lc)
                    VALUES (?, ?, ?)
                    ON CONFLICT (account_tag) DO UPDATE SET
                      read_lc = max(countdown_account_meta.read_lc, excluded.read_lc),
                      full_read_lc = max(countdown_account_meta.full_read_lc, excluded.full_read_lc)
                    """,
                arguments: [accountTag, readLc, readLc]
            )
        } else {
            try db.execute(
                sql: """
                    INSERT INTO countdown_account_meta (account_tag, read_lc, full_read_lc)
                    VALUES (?, ?, -1)
                    ON CONFLICT (account_tag) DO UPDATE SET
                      read_lc = max(countdown_account_meta.read_lc, excluded.read_lc)
                    """,
                arguments: [accountTag, readLc]
            )
        }
        return try readMeta(accountTag: accountTag, in: db)
    }

    @discardableResult
    static func recordQueueReadCompletion(
        accountTag: String,
        readLc: Int64,
        reachedHead: Bool,
        in store: MessagesStore
    ) async throws -> CountdownAccountMeta {
        try await store.write { db in
            try Self.recordQueueReadCompletion(
                accountTag: accountTag,
                readLc: readLc,
                reachedHead: reachedHead,
                in: db
            )
        }
    }

    @discardableResult
    nonisolated static func advanceReadLc(
        accountTag: String,
        to readLc: Int64,
        in db: Database
    ) throws -> CountdownAccountMeta {
        try recordQueueReadCompletion(accountTag: accountTag, readLc: readLc, reachedHead: false, in: db)
    }

    @discardableResult
    nonisolated static func advanceFullReadLc(
        accountTag: String,
        to readLc: Int64,
        in db: Database
    ) throws -> CountdownAccountMeta {
        try recordQueueReadCompletion(accountTag: accountTag, readLc: readLc, reachedHead: true, in: db)
    }

    /// Durable monotonic floor for `nextLc` computed from SQLite tables for `accountTag`, ensuring
    /// `nextLc` starts strictly above every stored watermark, action, cut, stop, and card sighting.
    nonisolated static func durableNextLcFloor(accountTag: String, in db: Database) throws -> Int64 {
        guard !accountTag.isEmpty else { return CountdownChoices.initialLc }
        let meta = try readMeta(accountTag: accountTag, in: db)
        let maxActionLc = try Int64.fetchOne(
            db,
            sql: "SELECT max(lc) FROM countdown_action WHERE account_tag = ? OR account_tag = ''",
            arguments: [accountTag]
        ) ?? 0
        let maxCutLc = try Int64.fetchOne(
            db,
            sql: "SELECT max(cut_lc) FROM countdown_cut WHERE account_tag = ? OR account_tag = ''",
            arguments: [accountTag]
        ) ?? 0
        let maxStopLc = try Int64.fetchOne(
            db,
            sql: "SELECT max(stop_lc) FROM countdown_local WHERE (account_tag = ? OR account_tag = '') AND stop_lc IS NOT NULL",
            arguments: [accountTag]
        ) ?? 0
        let maxSeenLc = try Int64.fetchOne(
            db,
            sql: "SELECT max(coalesce(seen_lc, seen_drain)) FROM countdown_card_local WHERE account_tag = ? OR account_tag = ''",
            arguments: [accountTag]
        ) ?? 0
        let highestUsed = max(meta.readLc, meta.fullReadLc, maxActionLc, maxCutLc, maxStopLc, maxSeenLc, 0)
        return max(CountdownChoices.initialLc, highestUsed + 1)
    }

    // MARK: Suppression Cuts (countdown_cut)

    nonisolated static func readCut(
        accountTag: String,
        key: String,
        in db: Database
    ) throws -> CountdownCutRecord? {
        guard !accountTag.isEmpty, !key.isEmpty else { return nil }
        guard let row = try Row.fetchOne(
            db,
            sql: """
                SELECT key, cut_lc, provisional_at_ms, expires_at_ms
                FROM countdown_cut
                WHERE (account_tag = ? OR account_tag = '') AND key = ?
                ORDER BY CASE WHEN account_tag = '' THEN 1 ELSE 0 END
                LIMIT 1
                """,
            arguments: [accountTag, key]
        ) else {
            return nil
        }
        return CountdownCutRecord(
            key: row["key"],
            cutLc: row["cut_lc"],
            provisionalAtMs: (row["provisional_at_ms"] as Int64?).map { UInt64(max(0, $0)) },
            expiresAtMs: UInt64(max(0, row["expires_at_ms"] as Int64))
        )
    }

    static func readCut(
        accountTag: String,
        key: String,
        from store: MessagesStore
    ) async throws -> CountdownCutRecord? {
        try await store.read { db in
            try Self.readCut(accountTag: accountTag, key: key, in: db)
        }
    }

    nonisolated static func readAllCuts(
        accountTag: String,
        in db: Database
    ) throws -> [String: CountdownCutRecord] {
        guard !accountTag.isEmpty else { return [:] }
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT account_tag, key, cut_lc, provisional_at_ms, expires_at_ms
                FROM countdown_cut
                WHERE account_tag = ? OR account_tag = ''
                ORDER BY CASE WHEN account_tag = '' THEN 0 ELSE 1 END, key ASC
                """,
            arguments: [accountTag]
        )
        var byKey: [String: CountdownCutRecord] = [:]
        for row in rows {
            let key: String = row["key"]
            byKey[key] = CountdownCutRecord(
                key: key,
                cutLc: row["cut_lc"],
                provisionalAtMs: (row["provisional_at_ms"] as Int64?).map { UInt64(max(0, $0)) },
                expiresAtMs: UInt64(max(0, row["expires_at_ms"] as Int64))
            )
        }
        return byKey
    }

    static func readAllCuts(
        accountTag: String,
        from store: MessagesStore
    ) async throws -> [String: CountdownCutRecord] {
        try await store.read { db in
            try Self.readAllCuts(accountTag: accountTag, in: db)
        }
    }

    /// Upserts a suppression cut for `(accountTag, key)` keeping `cut_lc = max(old, new)` and
    /// `expires_at_ms = max(old, new)`, adopting any legacy `account_tag = ''` backfilled cut.
    @discardableResult
    nonisolated static func upsertCut(
        accountTag: String,
        key: String,
        cutLc: Int64,
        provisionalAtMs: UInt64? = nil,
        expiresAtMs: UInt64,
        in db: Database
    ) throws -> CountdownCutRecord {
        guard !accountTag.isEmpty, !key.isEmpty else {
            return CountdownCutRecord(key: key, cutLc: cutLc, provisionalAtMs: provisionalAtMs, expiresAtMs: expiresAtMs)
        }
        var mergedCutLc = cutLc
        var mergedExpiresAt = Int64(clamping: expiresAtMs)
        if let legacy = try Row.fetchOne(
            db,
            sql: "SELECT cut_lc, expires_at_ms FROM countdown_cut WHERE account_tag = '' AND key = ?",
            arguments: [key]
        ) {
            mergedCutLc = max(mergedCutLc, legacy["cut_lc"] as Int64)
            mergedExpiresAt = max(mergedExpiresAt, legacy["expires_at_ms"] as Int64)
            try db.execute(sql: "DELETE FROM countdown_cut WHERE account_tag = '' AND key = ?", arguments: [key])
        }
        try db.execute(
            sql: """
                INSERT INTO countdown_cut (account_tag, key, cut_lc, provisional_at_ms, expires_at_ms)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT (account_tag, key) DO UPDATE SET
                  cut_lc = max(countdown_cut.cut_lc, excluded.cut_lc),
                  provisional_at_ms = CASE
                    WHEN excluded.provisional_at_ms IS NULL THEN NULL
                    WHEN countdown_cut.provisional_at_ms IS NULL THEN excluded.provisional_at_ms
                    ELSE max(countdown_cut.provisional_at_ms, excluded.provisional_at_ms)
                  END,
                  expires_at_ms = max(countdown_cut.expires_at_ms, excluded.expires_at_ms)
                """,
            arguments: [
                accountTag,
                key,
                mergedCutLc,
                provisionalAtMs.map { Int64(clamping: $0) },
                mergedExpiresAt,
            ]
        )
        return try readCut(accountTag: accountTag, key: key, in: db)
            ?? CountdownCutRecord(key: key, cutLc: mergedCutLc, provisionalAtMs: provisionalAtMs, expiresAtMs: UInt64(max(0, mergedExpiresAt)))
    }

    @discardableResult
    static func upsertCut(
        accountTag: String,
        key: String,
        cutLc: Int64,
        provisionalAtMs: UInt64? = nil,
        expiresAtMs: UInt64,
        in store: MessagesStore
    ) async throws -> CountdownCutRecord {
        try await store.write { db in
            try Self.upsertCut(
                accountTag: accountTag,
                key: key,
                cutLc: cutLc,
                provisionalAtMs: provisionalAtMs,
                expiresAtMs: expiresAtMs,
                in: db
            )
        }
    }

    /// Raises `provisional_at_ms` and `expires_at_ms` on an existing cut without changing `cut_lc`
    /// (G11 provisional cut refresh, §3.1).
    @discardableResult
    nonisolated static func raiseProvisionalCutTime(
        accountTag: String,
        key: String,
        provisionalAtMs: UInt64,
        expiresAtMs: UInt64,
        in db: Database
    ) throws -> CountdownCutRecord? {
        guard !accountTag.isEmpty, !key.isEmpty else { return nil }
        let prov = Int64(clamping: provisionalAtMs)
        let exp = Int64(clamping: expiresAtMs)
        try db.execute(
            sql: """
                UPDATE countdown_cut
                SET provisional_at_ms = CASE
                      WHEN provisional_at_ms IS NULL THEN ?
                      ELSE max(provisional_at_ms, ?)
                    END,
                    expires_at_ms = max(expires_at_ms, ?)
                WHERE account_tag = ? AND key = ?
                """,
            arguments: [prov, prov, exp, accountTag, key]
        )
        return try readCut(accountTag: accountTag, key: key, in: db)
    }

    @discardableResult
    static func raiseProvisionalCutTime(
        accountTag: String,
        key: String,
        provisionalAtMs: UInt64,
        expiresAtMs: UInt64,
        in store: MessagesStore
    ) async throws -> CountdownCutRecord? {
        try await store.write { db in
            try Self.raiseProvisionalCutTime(
                accountTag: accountTag,
                key: key,
                provisionalAtMs: provisionalAtMs,
                expiresAtMs: expiresAtMs,
                in: db
            )
        }
    }

    // MARK: Chat Leave Counters (countdown_chat_cut)

    nonisolated static func readChatCut(
        accountTag: String,
        conversationServerID: String,
        in db: Database
    ) throws -> CountdownChatCutRecord? {
        guard !accountTag.isEmpty, !conversationServerID.isEmpty else { return nil }
        guard let row = try Row.fetchOne(
            db,
            sql: """
                SELECT conversation_server_id, leaves_seen, leaves_cut
                FROM countdown_chat_cut
                WHERE account_tag = ? AND conversation_server_id = ?
                """,
            arguments: [accountTag, conversationServerID]
        ) else {
            return nil
        }
        return CountdownChatCutRecord(
            conversationServerID: row["conversation_server_id"],
            leavesSeen: Int(row["leaves_seen"] as Int64),
            leavesCut: Int(row["leaves_cut"] as Int64)
        )
    }

    nonisolated static func readAllChatCuts(
        accountTag: String,
        in db: Database
    ) throws -> [String: CountdownChatCutRecord] {
        guard !accountTag.isEmpty else { return [:] }
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT conversation_server_id, leaves_seen, leaves_cut
                FROM countdown_chat_cut
                WHERE account_tag = ?
                ORDER BY conversation_server_id ASC
                """,
            arguments: [accountTag]
        )
        var out: [String: CountdownChatCutRecord] = [:]
        for row in rows {
            let conv: String = row["conversation_server_id"]
            out[conv] = CountdownChatCutRecord(
                conversationServerID: conv,
                leavesSeen: Int(row["leaves_seen"] as Int64),
                leavesCut: Int(row["leaves_cut"] as Int64)
            )
        }
        return out
    }

    nonisolated static func readPendingChatLeaveCuts(
        accountTag: String,
        in db: Database
    ) throws -> [CountdownChatCutRecord] {
        guard !accountTag.isEmpty else { return [] }
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT conversation_server_id, leaves_seen, leaves_cut
                FROM countdown_chat_cut
                WHERE account_tag = ? AND leaves_seen > leaves_cut
                ORDER BY conversation_server_id ASC
                """,
            arguments: [accountTag]
        )
        return rows.map { row in
            CountdownChatCutRecord(
                conversationServerID: row["conversation_server_id"],
                leavesSeen: Int(row["leaves_seen"] as Int64),
                leavesCut: Int(row["leaves_cut"] as Int64)
            )
        }
    }

    /// Increments `leaves_seen` for `(accountTag, conversationServerID)` when a leave/removal is
    /// stored in the fold (G11).
    @discardableResult
    nonisolated static func recordChatLeaveSeen(
        accountTag: String,
        conversationServerID: String,
        in db: Database
    ) throws -> CountdownChatCutRecord {
        guard !accountTag.isEmpty, !conversationServerID.isEmpty else {
            return CountdownChatCutRecord(conversationServerID: conversationServerID)
        }
        try db.execute(
            sql: """
                INSERT INTO countdown_chat_cut (account_tag, conversation_server_id, leaves_seen, leaves_cut)
                VALUES (?, ?, 1, 0)
                ON CONFLICT (account_tag, conversation_server_id) DO UPDATE SET
                  leaves_seen = countdown_chat_cut.leaves_seen + 1
                """,
            arguments: [accountTag, conversationServerID]
        )
        return try readChatCut(accountTag: accountTag, conversationServerID: conversationServerID, in: db)
            ?? CountdownChatCutRecord(conversationServerID: conversationServerID, leavesSeen: 1, leavesCut: 0)
    }

    @discardableResult
    static func recordChatLeaveSeen(
        accountTag: String,
        conversationServerID: String,
        in store: MessagesStore
    ) async throws -> CountdownChatCutRecord {
        try await store.write { db in
            try Self.recordChatLeaveSeen(accountTag: accountTag, conversationServerID: conversationServerID, in: db)
        }
    }

    @discardableResult
    nonisolated static func setChatLeavesSeen(
        accountTag: String,
        conversationServerID: String,
        leavesSeen: Int,
        in db: Database
    ) throws -> CountdownChatCutRecord {
        guard !accountTag.isEmpty, !conversationServerID.isEmpty else {
            return CountdownChatCutRecord(conversationServerID: conversationServerID)
        }
        let target = max(0, leavesSeen)
        try db.execute(
            sql: """
                INSERT INTO countdown_chat_cut (account_tag, conversation_server_id, leaves_seen, leaves_cut)
                VALUES (?, ?, ?, 0)
                ON CONFLICT (account_tag, conversation_server_id) DO UPDATE SET
                  leaves_seen = max(countdown_chat_cut.leaves_seen, excluded.leaves_seen)
                """,
            arguments: [accountTag, conversationServerID, Int64(target)]
        )
        return try readChatCut(accountTag: accountTag, conversationServerID: conversationServerID, in: db)
            ?? CountdownChatCutRecord(conversationServerID: conversationServerID, leavesSeen: target, leavesCut: 0)
    }

    /// Advances `leaves_cut` monotonically up to `leaves_seen` after emitting a `.leaveCut`.
    @discardableResult
    nonisolated static func advanceChatLeavesCut(
        accountTag: String,
        conversationServerID: String,
        to leavesCut: Int,
        in db: Database
    ) throws -> CountdownChatCutRecord? {
        guard !accountTag.isEmpty, !conversationServerID.isEmpty else { return nil }
        try db.execute(
            sql: """
                UPDATE countdown_chat_cut
                SET leaves_cut = min(leaves_seen, max(leaves_cut, ?))
                WHERE account_tag = ? AND conversation_server_id = ?
                """,
            arguments: [Int64(max(0, leavesCut)), accountTag, conversationServerID]
        )
        return try readChatCut(accountTag: accountTag, conversationServerID: conversationServerID, in: db)
    }

    @discardableResult
    static func advanceChatLeavesCut(
        accountTag: String,
        conversationServerID: String,
        to leavesCut: Int,
        in store: MessagesStore
    ) async throws -> CountdownChatCutRecord? {
        try await store.write { db in
            try Self.advanceChatLeavesCut(
                accountTag: accountTag,
                conversationServerID: conversationServerID,
                to: leavesCut,
                in: db
            )
        }
    }

    // MARK: Lockstep Stop Helper (Q8)

    /// Clears `stop_lc`, `stop_mark`, and `stop_remove_open` on `countdown_local` in one row
    /// update, together with `stop_end_open = 0` on `countdown_card_local` (lead ruling Q8).
    nonisolated static func clearStopInLockstep(
        accountTag: String,
        key: String,
        in db: Database
    ) throws {
        guard !accountTag.isEmpty, !key.isEmpty else { return }
        try db.execute(
            sql: """
                UPDATE countdown_local
                SET stop_lc = NULL, stop_mark = 0, stop_remove_open = 0
                WHERE account_tag = ? AND key = ?
                """,
            arguments: [accountTag, key]
        )
        try db.execute(
            sql: """
                UPDATE countdown_card_local
                SET stop_end_open = 0
                WHERE account_tag = ? AND key = ?
                """,
            arguments: [accountTag, key]
        )
    }

    /// Anchors every provisional cut (`provisional_at_ms IS NOT NULL`) for `accountTag` to sampled
    /// server time `sampledNowMs` via `raiseProvisionalCutTime` (raising `expires_at_ms` without
    /// shrinking it or altering `cut_lc`), then clears `provisional_at_ms` so subsequent samples do
    /// not push the cut's expiry forward indefinitely (F1, G11).
    @discardableResult
    nonisolated static func refreshProvisionalCuts(
        accountTag: String,
        sampledNowMs: UInt64,
        in db: Database
    ) throws -> Int {
        guard !accountTag.isEmpty else { return 0 }
        let keys = try String.fetchAll(
            db,
            sql: """
                SELECT key FROM countdown_cut
                WHERE account_tag = ? AND provisional_at_ms IS NOT NULL
                """,
            arguments: [accountTag]
        )
        guard !keys.isEmpty else { return 0 }
        let anchoredExpiresAtMs = unreadAndCutExpiresAtMs(from: sampledNowMs)
        for key in keys {
            _ = try raiseProvisionalCutTime(
                accountTag: accountTag,
                key: key,
                provisionalAtMs: sampledNowMs,
                expiresAtMs: anchoredExpiresAtMs,
                in: db
            )
            try db.execute(
                sql: "UPDATE countdown_cut SET provisional_at_ms = NULL WHERE account_tag = ? AND key = ?",
                arguments: [accountTag, key]
            )
        }
        return keys.count
    }

    /// Cheap indexed check for whether `accountTag` has any provisional cut to anchor or any
    /// expired action/cut row eligible for G12 retention pruning at sampled server time `nowMs`.
    nonisolated static func hasDueRetentionWork(
        accountTag: String,
        nowMs: UInt64,
        in db: Database
    ) throws -> Bool {
        guard !accountTag.isEmpty else { return false }
        let cutoff = Int64(clamping: nowMs)
        if try db.int(
            "SELECT 1 FROM countdown_cut WHERE account_tag = ? AND provisional_at_ms IS NOT NULL LIMIT 1",
            [accountTag]
        ) != nil { return true }
        if try db.int(
            "SELECT 1 FROM countdown_action WHERE (account_tag = ? OR account_tag = '') AND unread = 1 AND expires_at_ms <= ? LIMIT 1",
            [accountTag, cutoff]
        ) != nil { return true }
        if try db.int(
            """
            SELECT 1 FROM countdown_action
            WHERE (account_tag = ? OR account_tag = '')
              AND unread = 0
              AND expires_at_ms <= ?
              AND NOT EXISTS (
                SELECT 1 FROM countdown_action active
                WHERE active.account_tag = countdown_action.account_tag
                  AND active.key = countdown_action.key
                  AND active.unread = 0
                  AND active.sent_state IN (0, 1)
              )
            LIMIT 1
            """,
            [accountTag, cutoff]
        ) != nil { return true }
        if try db.int(
            "SELECT 1 FROM countdown_cut WHERE account_tag = ? AND expires_at_ms <= ? LIMIT 1",
            [accountTag, cutoff]
        ) != nil { return true }
        return false
    }

    /// Earliest future G12 retention expiry timestamp (`> nowMs`) across unread actions, prunable
    /// terminal held actions, and suppression cuts for `accountTag` (F1, G12).
    nonisolated static func nextRetentionBoundaryMs(
        accountTag: String,
        after nowMs: UInt64,
        in db: Database
    ) throws -> UInt64? {
        guard !accountTag.isEmpty else { return nil }
        let cutoff = Int64(clamping: nowMs)
        let unreadMin = try Int64.fetchOne(
            db,
            sql: """
                SELECT min(expires_at_ms)
                FROM countdown_action
                WHERE (account_tag = ? OR account_tag = '') AND unread = 1 AND expires_at_ms > ?
                """,
            arguments: [accountTag, cutoff]
        )
        let heldMin = try Int64.fetchOne(
            db,
            sql: """
                SELECT min(expires_at_ms)
                FROM countdown_action
                WHERE (account_tag = ? OR account_tag = '')
                  AND unread = 0
                  AND expires_at_ms > ?
                  AND NOT EXISTS (
                    SELECT 1 FROM countdown_action active
                    WHERE active.account_tag = countdown_action.account_tag
                      AND active.key = countdown_action.key
                      AND active.unread = 0
                      AND active.sent_state IN (0, 1)
                  )
                """,
            arguments: [accountTag, cutoff]
        )
        let cutMin = try Int64.fetchOne(
            db,
            sql: """
                SELECT min(expires_at_ms)
                FROM countdown_cut
                WHERE account_tag = ? AND expires_at_ms > ?
                """,
            arguments: [accountTag, cutoff]
        )
        let candidates = [unreadMin, heldMin, cutMin].compactMap { $0 }.filter { $0 > 0 }.map { UInt64($0) }
        return candidates.min()
    }

    // MARK: G12 Retention Pruning

    /// Prunes expired `countdown_action` and `countdown_cut` rows for `accountTag` at sampled
    /// server time `nowMs` (G12, G2, l3b-design-plan §5.4):
    /// - Skips completely when `nowMs == nil` (clock unsampled, G2).
    /// - Unread taps (`unread = 1`): pruned when `expires_at_ms <= nowMs` (1 day + 4 h 30 min from
    ///   `tapped_at_ms`); clears any `stop_lc`/`stop_mark` owned by a pruned unread tap in lockstep.
    /// - Held actions (`unread = 0`): pruned when `expires_at_ms <= nowMs` (1 day after end) AND no
    ///   held action for `(account_tag, key)` is still `queued` (0) or `inFlight` (1).
    /// - Cuts (`countdown_cut`): pruned when `expires_at_ms <= nowMs` (1 day + 4 h 30 min).
    @discardableResult
    nonisolated static func pruneExpired(
        accountTag: String,
        nowMs: UInt64?,
        in db: Database
    ) throws -> CountdownRetentionResult {
        guard !accountTag.isEmpty, let nowMs else { return CountdownRetentionResult() }
        let cutoff = Int64(clamping: nowMs)

        let expiringUnread = try Row.fetchAll(
            db,
            sql: """
                SELECT key, lc
                FROM countdown_action
                WHERE account_tag = ? AND unread = 1 AND expires_at_ms <= ?
                """,
            arguments: [accountTag, cutoff]
        ).map { (key: $0["key"] as String, lc: $0["lc"] as Int64) }

        try db.execute(
            sql: """
                DELETE FROM countdown_action
                WHERE account_tag = ? AND unread = 1 AND expires_at_ms <= ?
                """,
            arguments: [accountTag, cutoff]
        )
        let prunedUnread = db.changesCount

        var clearedStops = 0
        for item in expiringUnread {
            try db.execute(
                sql: """
                    UPDATE countdown_local
                    SET stop_lc = NULL, stop_mark = 0, stop_remove_open = 0
                    WHERE account_tag = ? AND key = ? AND stop_lc = ?
                    """,
                arguments: [accountTag, item.key, item.lc]
            )
            if db.changesCount > 0 {
                clearedStops += 1
                try db.execute(
                    sql: """
                        UPDATE countdown_card_local
                        SET stop_end_open = 0
                        WHERE account_tag = ? AND key = ?
                        """,
                    arguments: [accountTag, item.key]
                )
            }
        }

        try db.execute(
            sql: """
                DELETE FROM countdown_action
                WHERE (account_tag = ? OR account_tag = '')
                  AND unread = 0
                  AND expires_at_ms <= ?
                  AND NOT EXISTS (
                    SELECT 1 FROM countdown_action active
                    WHERE active.account_tag = countdown_action.account_tag
                      AND active.key = countdown_action.key
                      AND active.unread = 0
                      AND active.sent_state IN (0, 1)
                  )
                """,
            arguments: [accountTag, cutoff]
        )
        let prunedHeld = db.changesCount

        try db.execute(
            sql: """
                DELETE FROM countdown_cut
                WHERE account_tag = ? AND expires_at_ms <= ?
                """,
            arguments: [accountTag, cutoff]
        )
        let prunedCuts = db.changesCount

        return CountdownRetentionResult(
            prunedUnreadActions: prunedUnread,
            prunedHeldActions: prunedHeld,
            prunedCuts: prunedCuts,
            clearedStops: clearedStops
        )
    }

    @discardableResult
    static func pruneExpired(
        accountTag: String,
        nowMs: UInt64?,
        in store: MessagesStore
    ) async throws -> CountdownRetentionResult {
        guard !accountTag.isEmpty, let nowMs else { return CountdownRetentionResult() }
        return try await store.write { db in
            try Self.pruneExpired(accountTag: accountTag, nowMs: nowMs, in: db)
        }
    }
}
