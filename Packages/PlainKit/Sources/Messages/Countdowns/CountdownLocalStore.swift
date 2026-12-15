import Foundation
import MessagesCore
import PlainSQLite

// SQLite persistence for per-key countdown effects local state (`countdown_local` +
// `countdown_card_local`, migration `m19.countdown-effects`, l2-design-plan §5.4). Every read and
// write runs on `MessagesStore`'s background queues (never the main thread) and writes zero log
// lines (V5).

enum CountdownLocalStore {
    /// Reads every countdown key's `CountdownLocalState` and child card rows scoped to
    /// `accountTag`, applying NSE removal marks from `markedKeys`. Legacy `m18` backfilled rows
    /// (stored with `account_tag = ''`) are adopted when no row exists for `accountTag` yet; rows
    /// belonging to another non-empty `accountTag` are never read.
    nonisolated static func readAll(
        accountTag: String,
        markedKeys: Set<String> = [],
        in db: Database
    ) throws -> [String: CountdownLocalState] {
        guard !accountTag.isEmpty else { return [:] }
        var states: [String: CountdownLocalState] = [:]
        var chosenTagByKey: [String: String] = [:]

        // Order legacy '' rows first so an account-tagged row for the same key always wins.
        let localRows = try Row.fetchAll(
            db,
            sql: """
                SELECT account_tag, key, rem_state, rem_fire_ms, rem_arming_fire_ms, rem_redacted,
                  rem_decided_consumed, verification_end_ms, stop_lc, stop_mark, stop_remove_open,
                  seen_boot, gone_boot, delivered_end_ms, chat_opened, row_answered_nothing, start_intent,
                  cant_rem_applied_lc
                FROM countdown_local
                WHERE account_tag = ? OR account_tag = ''
                ORDER BY CASE WHEN account_tag = '' THEN 0 ELSE 1 END, key
                """,
            arguments: [accountTag]
        )
        for row in localRows {
            let tag: String = row["account_tag"]
            let key: String = row["key"]
            let remStateRaw = (row["rem_state"] as Int64?) ?? 0
            let remFireMs = (row["rem_fire_ms"] as Int64?).map { UInt64(max(0, $0)) }
            let remArmingFireMs = (row["rem_arming_fire_ms"] as Int64?).map { UInt64(max(0, $0)) }
            let remDecidedConsumed = ((row["rem_decided_consumed"] as Int64?) ?? 0) != 0
            let rem: CountdownRemState = switch remStateRaw {
            case 1: .arming(fireServerMs: remArmingFireMs ?? remFireMs ?? 0)
            case 2: .armed
            case 3: .removing(decidedConsumed: remDecidedConsumed)
            case 4: .consumed
            default: .none
            }
            let rawStopLc = row["stop_lc"] as Int64?
            let rawStopMark = ((row["stop_mark"] as Int64?) ?? 0) != 0
            let resolvedStopLc: Int64? = rawStopLc ?? (rawStopMark ? 0 : nil)
            states[key] = CountdownLocalState(
                rem: rem,
                remFireServerMs: remFireMs,
                remRedacted: ((row["rem_redacted"] as Int64?) ?? 0) != 0,
                verificationEndServerMs: (row["verification_end_ms"] as Int64?).map { UInt64(max(0, $0)) },
                stopLc: resolvedStopLc,
                stopMark: resolvedStopLc != nil,
                stopRemoveOpen: ((row["stop_remove_open"] as Int64?) ?? 0) != 0,
                stopEndOpen: [],
                nseMark: markedKeys.contains(key),
                seenCardIDs: [],
                seenBoot: (row["seen_boot"] as Int64?) ?? 0,
                seenLcByCardID: [:],
                goneBoot: row["gone_boot"] as Int64?,
                endingCardIDs: [],
                verifiedCardIDs: [],
                startIntentCardID: row["start_intent"] as String?,
                deliveredEndServerMs: (row["delivered_end_ms"] as Int64?).map { UInt64(max(0, $0)) },
                chatOpened: ((row["chat_opened"] as Int64?) ?? 0) != 0,
                rowAnsweredNothing: ((row["row_answered_nothing"] as Int64?) ?? 0) != 0,
                cantRemAppliedLc: row["cant_rem_applied_lc"] as Int64?
            )
            chosenTagByKey[key] = tag
        }

        let cardRows = try Row.fetchAll(
            db,
            sql: """
                SELECT account_tag, key, activity_id, seen, verified, ending, stop_end_open, seen_lc, seen_drain
                FROM countdown_card_local
                WHERE account_tag = ? OR account_tag = ''
                ORDER BY key, activity_id
                """,
            arguments: [accountTag]
        )
        for row in cardRows {
            let tag: String = row["account_tag"]
            let key: String = row["key"]
            if let chosen = chosenTagByKey[key] {
                guard chosen == tag else { continue }
            } else {
                guard tag == accountTag else { continue }
            }
            let activityID: String = row["activity_id"]
            var state = states[key] ?? CountdownLocalState(nseMark: markedKeys.contains(key))
            if ((row["seen"] as Int64?) ?? 0) != 0 { state.seenCardIDs.append(activityID) }
            if ((row["verified"] as Int64?) ?? 0) != 0 { state.verifiedCardIDs.append(activityID) }
            if ((row["ending"] as Int64?) ?? 0) != 0 { state.endingCardIDs.append(activityID) }
            if ((row["stop_end_open"] as Int64?) ?? 0) != 0 { state.stopEndOpen.append(activityID) }
            if let seenLc = (row["seen_lc"] as Int64?) ?? (row["seen_drain"] as Int64?) {
                state.seenLcByCardID[activityID] = seenLc
            }
            states[key] = state
        }
        return states
    }

    /// Saves one key's `CountdownLocalState` and replaces its `countdown_card_local` rows for
    /// `accountTag` inside the caller's transaction. When sampled server time `nowMs` is provided,
    /// also stamps any unstamped `countdown_known` rows and prunes rows past
    /// `CountdownChoices.effectsRecordTTLMs` (plan G12); skips when `nowMs` is `nil` (unsampled).
    nonisolated static func save(
        _ state: CountdownLocalState,
        for key: String,
        accountTag: String,
        nowMs: UInt64? = nil,
        in db: Database
    ) throws {
        guard !accountTag.isEmpty, !key.isEmpty else { return }
        let remState: Int64
        let remArmingFireMs: Int64?
        let remDecidedConsumed: Int64
        switch state.rem {
        case .none:
            remState = 0
            remArmingFireMs = nil
            remDecidedConsumed = 0
        case .arming(let fireServerMs):
            remState = 1
            remArmingFireMs = Int64(clamping: fireServerMs)
            remDecidedConsumed = 0
        case .armed:
            remState = 2
            remArmingFireMs = nil
            remDecidedConsumed = 0
        case .removing(let decidedConsumed):
            remState = 3
            remArmingFireMs = nil
            remDecidedConsumed = decidedConsumed ? 1 : 0
        case .consumed:
            remState = 4
            remArmingFireMs = nil
            remDecidedConsumed = 0
        }

        // Adopt and clear any legacy m18 backfilled row for this key, preserving legacy suppressed.
        let legacySuppressed = (try db.int(
            "SELECT suppressed FROM countdown_local WHERE account_tag = '' AND key = ?",
            [key]
        )) ?? 0
        try db.execute(sql: "DELETE FROM countdown_local WHERE account_tag = '' AND key = ?", arguments: [key])
        try db.execute(sql: "DELETE FROM countdown_card_local WHERE account_tag = '' AND key = ?", arguments: [key])

        // Q8: `stop_lc` and `stop_mark` are always written in lockstep in the same row update
        // (`stopMark == (stopLc != nil)`).
        let resolvedStopLc: Int64? = state.stopLc ?? (state.stopMark ? 0 : nil)
        let resolvedStopMark: Int64 = resolvedStopLc != nil ? 1 : 0

        try db.execute(
            sql: """
                INSERT INTO countdown_local (
                  account_tag, key, suppressed, rem_state, rem_fire_ms, rem_arming_fire_ms, rem_redacted,
                  rem_decided_consumed, verification_end_ms, stop_lc, stop_mark, stop_remove_open,
                  seen_boot, gone_boot, delivered_end_ms, chat_opened, row_answered_nothing, start_intent,
                  cant_rem_applied_lc
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (account_tag, key) DO UPDATE SET
                  suppressed = max(countdown_local.suppressed, excluded.suppressed),
                  rem_state = excluded.rem_state,
                  rem_fire_ms = excluded.rem_fire_ms,
                  rem_arming_fire_ms = excluded.rem_arming_fire_ms,
                  rem_redacted = excluded.rem_redacted,
                  rem_decided_consumed = excluded.rem_decided_consumed,
                  verification_end_ms = excluded.verification_end_ms,
                  stop_lc = excluded.stop_lc,
                  stop_mark = excluded.stop_mark,
                  stop_remove_open = excluded.stop_remove_open,
                  seen_boot = excluded.seen_boot,
                  gone_boot = excluded.gone_boot,
                  delivered_end_ms = excluded.delivered_end_ms,
                  chat_opened = excluded.chat_opened,
                  row_answered_nothing = excluded.row_answered_nothing,
                  start_intent = excluded.start_intent,
                  cant_rem_applied_lc = excluded.cant_rem_applied_lc
                """,
            arguments: [
                accountTag,
                key,
                legacySuppressed,
                remState,
                state.remFireServerMs.map { Int64(clamping: $0) },
                remArmingFireMs,
                state.remRedacted ? 1 : 0,
                remDecidedConsumed,
                state.verificationEndServerMs.map { Int64(clamping: $0) },
                resolvedStopLc,
                resolvedStopMark,
                state.stopRemoveOpen ? 1 : 0,
                state.seenBoot,
                state.goneBoot,
                state.deliveredEndServerMs.map { Int64(clamping: $0) },
                state.chatOpened ? 1 : 0,
                state.rowAnsweredNothing ? 1 : 0,
                state.startIntentCardID,
                state.cantRemAppliedLc,
            ]
        )

        try db.execute(
            sql: "DELETE FROM countdown_card_local WHERE account_tag = ? AND key = ?",
            arguments: [accountTag, key]
        )
        let seenSet = Set(state.seenCardIDs)
        let verifiedSet = Set(state.verifiedCardIDs)
        let endingSet = Set(state.endingCardIDs)
        let stopEndSet = Set(state.stopEndOpen)
        var cardIDs = seenSet.union(verifiedSet).union(endingSet).union(stopEndSet)
        cardIDs.formUnion(state.seenLcByCardID.keys)
        for cardID in cardIDs.sorted() {
            let verified = verifiedSet.contains(cardID)
            try db.execute(
                sql: """
                    INSERT INTO countdown_card_local (
                      account_tag, key, activity_id, is_local, seen, verified, ending, stop_end_open, seen_lc
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    accountTag,
                    key,
                    cardID,
                    verified ? 1 : 0,
                    seenSet.contains(cardID) ? 1 : 0,
                    verified ? 1 : 0,
                    endingSet.contains(cardID) ? 1 : 0,
                    stopEndSet.contains(cardID) ? 1 : 0,
                    state.seenLcByCardID[cardID],
                ]
            )
        }
        if let nowMs {
            try stampUnstampedKnown(nowMs: nowMs, in: db)
            try pruneKnown(nowMs: nowMs, in: db)
        }
    }

    /// Cutoff timestamp (ms) for `countdown_known` retention, reusing
    /// `CountdownChoices.effectsRecordTTLMs` (plan G12). Rows with `created_at <= cutoff` are past
    /// retention and pruned.
    nonisolated static func knownRetentionCutoff(nowMs: UInt64) -> Int64 {
        Int64(clamping: nowMs) - Int64(clamping: CountdownChoices.effectsRecordTTLMs)
    }

    /// Stamps `countdown_known` rows recorded while the clock was unsampled (`created_at IS NULL`)
    /// with the sampled server time (ms). Skips when `nowMs` is `nil` (clock unsampled, G2).
    nonisolated static func stampUnstampedKnown(nowMs: UInt64?, in db: Database) throws {
        guard let nowMs else { return }
        try db.execute(
            sql: "UPDATE countdown_known SET created_at = ? WHERE created_at IS NULL",
            arguments: [Int64(clamping: nowMs)]
        )
    }

    /// Deletes `countdown_known` rows past `CountdownChoices.effectsRecordTTLMs` (plan G12) using
    /// sampled server time (ms). Skips completely when `nowMs` is `nil` (clock unsampled, G2);
    /// unstamped rows (`created_at IS NULL`) are never pruned.
    nonisolated static func pruneKnown(nowMs: UInt64?, in db: Database) throws {
        guard let nowMs else { return }
        let cutoff = knownRetentionCutoff(nowMs: nowMs)
        try db.execute(
            sql: "DELETE FROM countdown_known WHERE created_at IS NOT NULL AND created_at <= ?",
            arguments: [cutoff]
        )
    }

    static func pruneKnown(nowMs: UInt64?, in store: MessagesStore) async throws {
        guard let nowMs else { return }
        try await store.write { db in
            try Self.pruneKnown(nowMs: nowMs, in: db)
        }
    }

    /// Stamps any unstamped `countdown_known` rows and prunes expired rows in one transaction.
    /// Skips completely when `nowMs` is `nil` (clock unsampled, G2).
    static func stampAndPruneKnown(nowMs: UInt64?, in store: MessagesStore) async throws {
        guard let nowMs else { return }
        try await store.write { db in
            try Self.stampUnstampedKnown(nowMs: nowMs, in: db)
            try Self.pruneKnown(nowMs: nowMs, in: db)
        }
    }

    static func readAll(
        accountTag: String,
        markedKeys: Set<String> = [],
        from store: MessagesStore
    ) async throws -> [String: CountdownLocalState] {
        try await store.read { db in
            try Self.readAll(accountTag: accountTag, markedKeys: markedKeys, in: db)
        }
    }

    static func save(
        _ state: CountdownLocalState,
        for key: String,
        accountTag: String,
        nowMs: UInt64? = nil,
        in store: MessagesStore
    ) async throws {
        try await store.write { db in
            try Self.save(state, for: key, accountTag: accountTag, nowMs: nowMs, in: db)
        }
    }
}

extension MessagesEngine {
    /// Reads every countdown key's local state and card rows for the signed-in account, off the
    /// main thread.
    func readCountdownLocalStates(accountTag: String, markedKeys: Set<String> = []) async -> [String: CountdownLocalState] {
        await boot()
        guard let store, !accountTag.isEmpty else { return [:] }
        let loaded = try? await CountdownLocalStore.readAll(
            accountTag: accountTag,
            markedKeys: markedKeys,
            from: store.base
        )
        return loaded ?? [:]
    }

    /// Saves one key's `CountdownLocalState` and its card rows in one SQLite transaction, off the
    /// main thread, only while the open store still belongs to `accountTag` and Sign Out has not
    /// opened for it. Returns `true` only when the write committed for `accountTag` (L2 r2 F3).
    @discardableResult
    func saveCountdownLocalState(_ state: CountdownLocalState, for key: String, accountTag: String, nowMs: UInt64? = nil) async -> Bool {
        await boot()
        guard !accountTag.isEmpty, !key.isEmpty else { return false }
        let signOutOpen = await countdownEffectsStore.isSignOutOpen(for: accountTag)
        guard !signOutOpen,
              let store, let account = own?.account,
              CountdownAccountTag.make(account: account, readingFrom: config.secrets) == accountTag
        else { return false }
        do {
            try await CountdownLocalStore.save(state, for: key, accountTag: accountTag, nowMs: nowMs, in: store.base)
            return true
        } catch {
            return false
        }
    }
}
