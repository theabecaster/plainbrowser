import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// Deleting the Plain Team chat tells Plain Team, and it deletes its copy (owner, 2026-12-10,
// "Delete my copy too"; docs/research/team-assistant-next.md §3, docs/decisions.md). The phone
// that deletes sends a `team_forget`, sealed to Plain Team's devices alone like every body to it.
// The delete's transaction records the notice owed (`team.forget`), and it stays owed until the
// server took it or refused it: no connection, a relaunch, or more than the outbox's one day of
// retries lose nothing. While Plain Team is blocked the server would drop it, so it waits for the
// unblock. The person's other phones learn of the delete from its sync and send nothing.
//
// A block can also lose a notice already sent (review r20): the server drops a post that reaches
// it after the block, and voids one still waiting in Plain Team's queue, while the post's answer
// says it was taken. So the record stays for `teamForgetUnsureAfter` after the server took it,
// and a block of Plain Team in that time, or while it is on its way, gives the notice a new
// client id in the block's own transaction (`teamForgetBlocked`): the old id's answer, whenever it
// comes, settles nothing, and the new one goes after the unblock (the server would take the old
// id as already sent).
extension MessagesEngine {
    /// The notice owed: its client id, and the DM it goes in.
    struct TeamForget: Codable, Equatable {
        var client: String
        var conversation: String
    }

    nonisolated static let teamForgetKey = "team.forget"

    /// In the delete's transaction: when `row` is the DM with Plain Team, a new notice is owed (it
    /// replaces one owed by an earlier delete, whose outbox row the delete removed).
    nonisolated static func oweTeamForget(_ row: Int64, server: ID16, team: ID16?, nowMs: UInt64, in db: Database) throws {
        guard try isTeamChat(row, team: team, in: db) else { return }
        let owed = TeamForget(client: Identifiers.makeClientID(nowMs: nowMs).uuidString, conversation: server.uuidString)
        try db.setEngineValue(teamForgetKey, try JSONEncoder().encode(owed))
    }

    /// Whether conversation `row` is the DM with Plain Team.
    nonisolated static func isTeamChat(_ row: Int64, team: ID16?, in db: Database) throws -> Bool {
        guard let team else { return false }
        return try db.int(
            """
            SELECT 1 FROM conversation c JOIN member m ON m.conversation_id = c.id JOIN contact k ON k.id = m.contact_id
            WHERE c.id = ? AND c.kind = 0 AND k.account_id = ?
            """,
            [row, team.uuidString]
        ) != nil
    }

    // MARK: The help log on this phone, after a delete here or on another phone (reviews r20, r22)

    nonisolated static let teamHelpEraseKey = "team.helpErase"

    /// In the transaction of a delete that came from another phone (its `sync` message or the
    /// settings record's `cleared`), before it is applied: when it deletes the DM with Plain Team,
    /// this phone's help log (a file the service keeps, `MessagesService.teamHelpLogURL`) is owed
    /// an erase. Recorded here, so a relaunch before the file is erased still erases it; true when
    /// it was. A new token each time: an erase done for an older delete does not clear it.
    ///
    /// `deleteID`: the delete's own id, in its sync and in the record's `cleared_by` (review r28).
    /// One delete reaches this phone twice, by the record and by the sync, in either order, and
    /// owes the erase once (`teamHelpEraseSeen`): a chat reopened between the two keeps its
    /// entries. Two deletes with the same cutoff have two ids, so each owes it. Without an id (an
    /// older sender): a `sync` owes the erase whatever this phone already cleared (review r23: a
    /// second delete with the same cutoff, after help entries that took no seq, must still erase
    /// this phone's log); the record, read again and again, owes it only when it clears more.
    nonisolated static func oweTeamHelpErase(
        _ row: Int64, through: UInt64, team: ID16?, nowMs: UInt64, repeated: Bool = false, deleteID: String? = nil, in db: Database
    ) throws -> Bool {
        guard let cleared = try db.int("SELECT cleared_seq FROM conversation WHERE id = ?", [row]),
              try isTeamChat(row, team: team, in: db)
        else { return false }
        // A delete with an id owes it once; a sync without one always; and the record whenever it
        // clears more than this phone did (an older sender's delete under a stale `cleared_by`).
        var owes = repeated
        if let deleteID { owes = try noteTeamHelpEraseSeen(deleteID, in: db) }
        if !repeated, UInt64(max(0, cleared)) < through { owes = true }
        guard owes else { return false }
        try db.setEngineValue(teamHelpEraseKey, try newTeamHelpEraseToken(nowMs: nowMs, in: db))
        return true
    }

    nonisolated static let teamHelpEraseSeenKey = "team.helpEraseSeen"
    nonisolated static let teamHelpEraseSerialKey = "team.helpEraseSerial"

    /// Records a delete's id as seen; false when it already was. The last
    /// `FixedChoices.teamHelpEraseSeenLimit` are kept.
    nonisolated static func noteTeamHelpEraseSeen(_ deleteID: String, in db: Database) throws -> Bool {
        var seen = try db.engineValue(teamHelpEraseSeenKey).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        guard !seen.contains(deleteID) else { return false }
        seen.append(deleteID)
        try db.setEngineValue(teamHelpEraseSeenKey, try JSONEncoder().encode(Array(seen.suffix(FixedChoices.teamHelpEraseSeenLimit))))
        return true
    }

    /// A new token, its serial one past the last (`TeamEraseToken`): the log's owner tells a newer
    /// delete from an older one by it, whatever the clock says (review r27).
    nonisolated static func newTeamHelpEraseToken(nowMs: UInt64, in db: Database) throws -> Data {
        let last = try db.engineValue(teamHelpEraseSerialKey).flatMap { UInt64(String(decoding: $0, as: UTF8.self)) } ?? 0
        try db.setEngineValue(teamHelpEraseSerialKey, Data(String(last + 1).utf8))
        return Data(TeamEraseToken.make(serial: last + 1, id: Identifiers.makeClientID(nowMs: nowMs).uuidString).utf8)
    }

    /// In the transaction of a delete made on this phone: when it deletes the DM with Plain Team,
    /// this phone's help log is owed an erase, as after a delete from another phone; true when it
    /// is. The help chat's own erase usually removes the file first, and the service then only
    /// confirms it; one that failed is tried again. Its id is seen here, so the record this phone
    /// reads back owes nothing again.
    nonisolated static func oweTeamHelpEraseHere(_ row: Int64, team: ID16?, nowMs: UInt64, deleteID: String, in db: Database) throws -> Bool {
        guard try isTeamChat(row, team: team, in: db) else { return false }
        _ = try noteTeamHelpEraseSeen(deleteID, in: db)
        try db.setEngineValue(teamHelpEraseKey, try newTeamHelpEraseToken(nowMs: nowMs, in: db))
        return true
    }

    /// Whether this phone's help log is owed an erase (its token), none is, or that cannot be
    /// read now (no store, a read that failed): unknown is never "none" (review r23), so the log's
    /// owner neither reads nor writes the file until the engine positively says none is owed.
    func teamHelpEraseState() async -> TeamHelpEraseState {
        guard let store else { return .unknown }
        do {
            let data = try await store.read { db in try db.engineValue(Self.teamHelpEraseKey) }
            guard let data else { return TeamHelpEraseState.none }
            return .owed(String(decoding: data, as: UTF8.self))
        } catch {
            return .unknown
        }
    }

    /// The help log's erase owed, if any: its token (nil also when it cannot be read).
    func teamHelpEraseOwed() async -> String? {
        if case .owed(let token) = await teamHelpEraseState() { return token }
        return nil
    }

    /// The help log was erased for `token`: owed no more, unless a newer delete owes it again.
    func teamHelpErased(_ token: String) async {
        guard let store else { return }
        _ = await store.attempt("messages.teamHelpErased") { db -> Void in
            if let data = try db.engineValue(Self.teamHelpEraseKey), String(decoding: data, as: UTF8.self) == token {
                try db.setEngineValue(Self.teamHelpEraseKey, nil)
            }
        }
    }

    /// The client id of the notice still owed, if any: not once the server took or refused it.
    func pendingTeamForget() async -> String? {
        guard let store else { return nil }
        let client = try? await store.read { db -> String? in
            guard let data = try db.engineValue(Self.teamForgetKey), let owed = try? JSONDecoder().decode(TeamForget.self, from: data),
                  let id = ID16(uuidString: owed.client)
            else { return nil }
            return try db.int("SELECT 1 FROM team_send WHERE client_id = ?", [id.bytes]) == nil ? owed.client : nil
        }
        return client ?? nil
    }

    /// In the transaction that records a block of Plain Team (here, from another phone, or from
    /// the account's list): a notice on its way, or taken within `teamForgetUnsureAfter`, may be
    /// lost to the block, so it is owed again under a new client id, and its outbox item goes
    /// (the unblock queues the new one). One refused, or taken longer ago, is done.
    nonisolated static func teamForgetBlocked(nowMs: UInt64, in db: Database) throws {
        guard let data = try db.engineValue(teamForgetKey), var owed = try? JSONDecoder().decode(TeamForget.self, from: data),
              let client = ID16(uuidString: owed.client)
        else { return }
        if let settled = try Row.fetchOne(db, sql: "SELECT state, at FROM team_send WHERE client_id = ?", arguments: [client.bytes]) {
            let at = UInt64(max(0, settled["at"] as Int64))
            if (settled["state"] as Int64) != 1 || nowMs >= at + UInt64(FixedChoices.teamForgetUnsureAfter * 1000) {
                try db.setEngineValue(teamForgetKey, nil)
                return
            }
        }
        try db.execute(sql: "DELETE FROM outbox WHERE client_id = ?", arguments: [client.bytes])
        owed.client = Identifiers.makeClientID(nowMs: nowMs).uuidString
        try db.setEngineValue(teamForgetKey, try JSONEncoder().encode(owed))
    }

    /// In the transaction that records a block of Plain Team (here, from another phone, or from
    /// the account's list): every body to Plain Team still on its way (a Send to Abe queued
    /// offline, one still sealing or posted) is withdrawn, its outbox item gone and its send
    /// refused, so its card says it did not go: the server drops it between blocked accounts and
    /// may still answer that it took it (Codex, 2026-12-16). `serverSince`: a block made on
    /// another phone, by the server's clock: a body the server took from then on was dropped too.
    /// (This phone's own block settles what is answered meanwhile as refused: `settle`.) The
    /// notice owed for a deleted chat is `teamForgetBlocked`'s, run first.
    nonisolated static func withdrawTeamBodies(team: ID16, serverSince: UInt64?, nowMs: UInt64, in db: Database) throws {
        let rows = try Row.fetchAll(db, sql: "SELECT client_id, content FROM outbox WHERE kind = ?", arguments: [StoredOutboxKind.control.rawValue])
        for row in rows {
            guard let content = try? JSONDecoder().decode(OutboxContent.self, from: row["content"] as Data), content.audience == .account,
                  content.toAccount.flatMap(ID16.init(uuidString:)) == team
            else { continue }
            let client: Data = row["client_id"]
            try db.execute(sql: "DELETE FROM outbox WHERE client_id = ?", arguments: [client])
            try db.execute(sql: "INSERT OR REPLACE INTO team_send (client_id, state, at) VALUES (?, 2, ?)", arguments: [client, Int64(nowMs)])
        }
        if let serverSince {
            try db.execute(
                sql: "UPDATE team_send SET state = 2, at = ? WHERE state = 1 AND server_at >= ?", arguments: [Int64(nowMs), Int64(clamping: serverSince)]
            )
        }
    }

    /// The notice owed goes, or waits. Refused (a key that is not the one the app ships), it is no
    /// longer owed; taken, it is no longer owed once `teamForgetUnsureAfter` has passed (a block
    /// before then sends it again, `teamForgetBlocked`). Plain Team blocked: it leaves the outbox
    /// and waits. In the outbox and given up for want of an answer: it goes again, whatever its
    /// age. Not queued yet: it is queued now. Runs after a delete, at each connection, and after
    /// a block or an unblock.
    func flushTeamForget() async {
        guard let team = config.plainTeam, let store else { return }
        let now = nowMs
        let queued = await store.attempt("messages.teamForget") { db -> Bool in
            guard let data = try db.engineValue(Self.teamForgetKey) else { return false }
            guard let owed = try? JSONDecoder().decode(TeamForget.self, from: data), let client = ID16(uuidString: owed.client),
                  let conversation = ID16(uuidString: owed.conversation)
            else {
                try db.setEngineValue(Self.teamForgetKey, nil)
                return false
            }
            if let settled = try Row.fetchOne(db, sql: "SELECT state, at FROM team_send WHERE client_id = ?", arguments: [client.bytes]) {
                let at = UInt64(max(0, settled["at"] as Int64))
                if (settled["state"] as Int64) != 1 || now >= at + UInt64(FixedChoices.teamForgetUnsureAfter * 1000) {
                    try db.setEngineValue(Self.teamForgetKey, nil)
                }
                return false
            }
            let state = try db.int("SELECT state FROM outbox WHERE client_id = ?", [client.bytes])
            if try db.int("SELECT 1 FROM block WHERE account_id = ?", [team.uuidString]) != nil {
                // The server drops content between blocked accounts and says it took it.
                if state != nil { try db.execute(sql: "DELETE FROM outbox WHERE client_id = ?", arguments: [client.bytes]) }
                return false
            }
            if let state {
                guard state == StoredOutboxState.failed.rawValue else { return false }
                // As `requeueUnanswered`, without its one-day window: the stored bundle, if any.
                try db.execute(
                    sql: """
                        UPDATE outbox SET state = CASE WHEN bundle IS NULL THEN 1 ELSE 2 END, attempts = 0, next_attempt_at = ?, created_at = ?,
                          last_error = NULL WHERE client_id = ?
                        """,
                    arguments: [Int64(now), Int64(now), client.bytes]
                )
                return true
            }
            // The DM's row stays after a delete (state deleted); without it nothing can be sealed.
            guard let row = try db.conversationRowID(conversation) else {
                try db.setEngineValue(Self.teamForgetKey, nil)
                return false
            }
            let content = OutboxContent(
                body: TeamBodies.forget(), envelopeClass: EnvelopeClass.control.rawValue, audience: .account, toAccount: team.uuidString
            )
            try Self.enqueue(content, kind: .control, clientID: client, conversationRow: row, messageID: nil, nowMs: now, in: db)
            return true
        }
        if queued == true { wakeOutbox() }
    }
}
