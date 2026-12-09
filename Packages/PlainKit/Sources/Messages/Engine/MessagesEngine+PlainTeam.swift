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
    func sendTeamBody(_ body: Data, conversationID: String) async throws -> String {
        guard let team = config.plainTeam else { throw TeamSendError.noPlainTeam }
        guard let store else { throw MessagesError.notSignedIn }
        let now = nowMs
        let client = Identifiers.makeClientID(nowMs: now)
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

    /// Of `clientIDs`, those still in the outbox (not yet taken by the server).
    func pendingTeamSends(_ clientIDs: [String]) async -> Set<String> {
        guard let store, !clientIDs.isEmpty else { return [] }
        let blobs = clientIDs.compactMap(ID16.init(uuidString:)).map(\.bytes)
        let marks = blobs.map { _ in "?" }.joined(separator: ",")
        let found = (try? await store.read { db in
            try Data.fetchAll(db, sql: "SELECT client_id FROM outbox WHERE client_id IN (\(marks)) AND state != ?", arguments: StatementArguments(
                blobs + [StoredOutboxState.accepted.rawValue as any DatabaseValueConvertible]
            ))
        }) ?? []
        return Set(found.compactMap { ID16(blob: $0)?.uuidString })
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
