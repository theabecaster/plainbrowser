import Foundation
import MessagesCore
import PlainSQLite

// Plain Team (docs/research/team-friend-design.md §18): the person's typed bodies to it, its
// account key for the trust anchor, and the kill switch the server keeps.
extension MessagesEngine {
    enum TeamSendError: Error { case noPlainTeam, noConversation }

    /// Queues a `team_report`, `team_q` or `team_consent` for Plain Team's devices only: class
    /// `control`, notify `none`, no copy to this account's other devices (§18). Returns the item's
    /// client id. Offline, it waits in the outbox and goes when the connection is back.
    /// `clientID`: the caller's own id, kept with what it sent, so the same body queued twice
    /// (a retry after a crash) is one item.
    func sendTeamBody(_ body: Data, conversationID: String, clientID: String? = nil) async throws -> String {
        guard let team = config.plainTeam else { throw TeamSendError.noPlainTeam }
        guard let store else { throw MessagesError.notSignedIn }
        let now = nowMs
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

    /// Where each of `clientIDs` stands: still in the outbox, taken by the server, or refused
    /// (`team_send`, written when the outbox settles it). An id in neither is not known here (a
    /// store that could not be read, or another account's).
    func teamSendStates(_ clientIDs: [String]) async -> [String: TeamSendState] {
        guard let store, !clientIDs.isEmpty else { return [:] }
        let ids = clientIDs.compactMap(ID16.init(uuidString:))
        let marks = ids.map { _ in "?" }.joined(separator: ",")
        let blobs = ids.map(\.bytes) as [any DatabaseValueConvertible]
        let rows = try? await store.read { db -> [(Data, Int64)] in
            // An item the outbox gave up on (failed) is refused as far as the chat is concerned:
            // its card is ready again.
            let pending = try Row.fetchAll(db, sql: "SELECT client_id, state FROM outbox WHERE client_id IN (\(marks))", arguments: StatementArguments(blobs))
                .map { ($0["client_id"] as Data, ($0["state"] as Int64) == StoredOutboxState.failed.rawValue ? Int64(2) : 0) }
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

    /// Plain Team's account key as this device pinned it (base64url), or nil when it has none
    /// yet. The service compares it with the shipped anchor (§6.2).
    func plainTeamAccountKey() async -> String? {
        guard let team = config.plainTeam, let store else { return nil }
        let raw = try? await store.read { db in
            try Data.fetchOne(db, sql: "SELECT account_key FROM contact WHERE account_id = ?", arguments: [team.uuidString])
        }
        return (raw ?? nil).map { Base64URL.encode($0) }
    }

    /// The provider cloud answers use when the server lets them run (`team_assist`, §8.6), else
    /// nil. A missing field, an old server or no answer means nil: layer 2 is never on by accident.
    func teamAssistProvider() async -> String? {
        guard let token else { return nil }
        let status: AuthWire.Status? = try? await api.call("GET", "/v1/account/status", token: token)
        guard status?.team_assist == "on", let provider = status?.team_ai_provider, !provider.isEmpty else { return nil }
        return provider
    }
}
