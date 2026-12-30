import Foundation
import MessagesCore
import PlainSQLite

extension MessagesEngine {
    enum TeamSendError: Error { case noPlainTeam, noConversation, badClientID }

    /// Sealed for Plain Team's devices only: class `control`, notify `none`, no copy to this
    /// account's other devices. Returns the item's client id. Offline, it waits in the outbox.
    /// `clientID`: the caller's own id, so the same body queued twice (a retry after a crash) is
    /// one item.
    func sendTeamBody(_ body: Data, conversationID: String, clientID: String? = nil) async throws -> String {
        guard let team = config.plainTeam else { throw TeamSendError.noPlainTeam }
        guard let store else { throw MessagesError.notSignedIn }
        let now = nowMs
        // An id the sealer would not take (it must be time-ordered) would sit in the outbox and
        // fail at its seal, so it is refused here.
        if let clientID, ID16(uuidString: clientID).flatMap(Identifiers.clientIDTimestamp) == nil { throw TeamSendError.badClientID }
        let client = clientID.flatMap(ID16.init(uuidString:)) ?? Identifiers.makeClientID(nowMs: now)
        let queued = try await store.write { db -> Bool in
            guard let row = try db.int("SELECT id FROM conversation WHERE server_id = ?", [conversationID]) else { return false }
            let content = OutboxContent(
                body: body, envelopeClass: EnvelopeClass.control.rawValue, audience: .account, toAccount: team.uuidString
            )
            try Self.enqueue(content, kind: .control, clientID: client, conversationRow: row, messageID: nil, nowMs: now, in: db)
            return true
        }
        guard queued else { throw TeamSendError.noConversation }
        wakeOutbox()
        return client.uuidString
    }

    /// Plain Team's picture in notifications: the app icon in use (a PNG, at most
    /// `snapshotAvatarMaxBytes`). The trust snapshot is written again with it, so a new icon needs
    /// no relaunch.
    func setPlainTeamPicture(_ png: Data?) async {
        let kept = png.flatMap { $0.isEmpty || $0.count > MessagesRules.snapshotAvatarMaxBytes ? nil : $0 }
        guard kept != plainTeamPicture else { return }
        plainTeamPicture = kept
        await writeTrustSnapshotIfNeeded()
    }

    func isPlainTeamDM(_ conversation: ID16) async -> Bool {
        guard let team = config.plainTeam, let store else { return false }
        let found = try? await store.read { db in
            try db.int(
                """
                SELECT 1 FROM conversation c JOIN member m ON m.conversation_id = c.id JOIN contact k ON k.id = m.contact_id
                WHERE c.server_id = ? AND c.kind = 0 AND k.account_id = ?
                """,
                [conversation.uuidString, team.uuidString]
            )
        }
        return (found ?? nil) != nil
    }

    /// Still in the outbox, taken by the server, or refused (`team_send`). An id in neither is not
    /// known here (a store that could not be read, or another account's).
    func teamSendStates(_ clientIDs: [String]) async -> [String: TeamSendState] {
        guard let store, !clientIDs.isEmpty else { return [:] }
        let ids = clientIDs.compactMap(ID16.init(uuidString:))
        let marks = ids.map { _ in "?" }.joined(separator: ",")
        let blobs = ids.map(\.bytes) as [any DatabaseValueConvertible]
        let rows = try? await store.read { db -> [(Data, Int64)] in
            // A failed try is still on its way: the outbox tries it again by itself, so the card
            // never offers a second send.
            let pending = try Row.fetchAll(db, sql: "SELECT client_id FROM outbox WHERE client_id IN (\(marks))", arguments: StatementArguments(blobs))
                .map { ($0["client_id"] as Data, Int64(0)) }
            let done = try Row.fetchAll(db, sql: "SELECT client_id, state FROM team_send WHERE client_id IN (\(marks))", arguments: StatementArguments(blobs))
            return pending + done.map { ($0["client_id"] as Data, $0["state"] as Int64) }
        }
        var out: [String: TeamSendState] = [:]
        for (blob, state) in rows ?? [] {
            guard let id = ID16(blob: blob)?.uuidString else { continue }
            out[id] = state == 0 ? .pending : state == 1 ? .taken : .refused
        }
        return out
    }

    /// As this device pinned it (base64url), or nil when it has none yet. The service compares it
    /// with the shipped anchor.
    func plainTeamAccountKey() async -> String? {
        guard let team = config.plainTeam, let store else { return nil }
        let raw = try? await store.read { db in
            try Data.fetchOne(db, sql: "SELECT account_key FROM contact WHERE account_id = ?", arguments: [team.uuidString])
        }
        return (raw ?? nil).map { Base64URL.encode($0) }
    }

    /// Whether `body` is a `team_q` whose `expires` (Unix seconds) has passed.
    nonisolated static func isExpiredTeamQuestion(_ body: Data, nowSeconds: UInt64) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any], object["t"] as? String == "team_q",
              let expires = (object["expires"] as? NSNumber)?.int64Value else { return false }
        return Int64(nowSeconds) >= expires
    }

    /// Nil for a missing field, an old server or no answer: cloud answers are never on by accident.
    func teamAssist() async -> TeamAssistOffer? {
        guard let token else { return nil }
        let status: AuthWire.Status? = try? await api.call("GET", "/v1/account/status", token: token)
        return TeamAssistOffer(assist: status?.team_assist, provider: status?.team_ai_provider)
    }
}
