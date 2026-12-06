import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// What a new connection repairs (docs/messages-api.md §6, §7; storage S6.11, S6.12): messages that
// gave up for want of an answer, the push token, the read positions this device could not send,
// and the account's read state from the unread summary.
extension MessagesEngine {
    /// The stream is up: everything that waited for the network goes now.
    func didConnect() async {
        await requeueUnanswered()
        if let pushToken, pushSentKey != pushKey(pushToken.token, sandbox: pushToken.sandbox) {
            await registerPushToken(pushToken.token, sandbox: pushToken.sandbox)
        }
        await resendReadPositions()
        await refreshUnread()
    }

    /// What `pushSentKey` holds for a token: the device, the token and its environment.
    func pushKey(_ token: Data, sandbox: Bool) -> String? {
        guard let own else { return nil }
        return "\(own.device.uuidString):\(Hex.encode(token)):\(sandbox)"
    }

    /// Read positions the server has not confirmed (a read while offline, a failed send) go again.
    func resendReadPositions() async {
        guard let store else { return }
        let pending = (try? await store.read { db in
            try String.fetchAll(
                db, sql: "SELECT server_id FROM conversation WHERE read_seq > read_seq_sent AND state = 0"
            )
        }) ?? []
        for id in pending.compactMap(ID16.init(uuidString:)) { await sendReadPosition(id) }
    }

    /// Reads `GET /v1/unread` and moves this device's read positions up to the account's
    /// (storage S6.12). Positions only grow, so an older summary never brings back what was read.
    /// A conversation the summary leaves out has nothing unread on the server: what this device
    /// held before asking is read, unless the conversation is muted (the server does not count
    /// a muted conversation's messages, notifications §5).
    func refreshUnread() async {
        guard let store, let token else { return }
        let now = nowMs
        let before = (try? await store.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT id, server_id, last_seq FROM conversation
                    WHERE state = 0 AND unread_count > 0 AND (muted_until IS NULL OR muted_until <= ?)
                    """,
                arguments: [Int64(now)]
            ).map { (id: $0["id"] as Int64, server: $0["server_id"] as String, last: $0["last_seq"] as Int64) }
        }) ?? []
        let summary: Wire.UnreadSummary
        do { summary = try await api.call("GET", "/v1/unread", token: token) } catch {
            handleSessionError(error)
            return
        }
        let listed = Dictionary(summary.conversations.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { a, _ in a })
        let changed = (try? await store.write { db -> Bool in
            var changed = false
            for entry in summary.conversations {
                guard let id = try db.conversationRowID(entry.id) else { continue }
                let read = Int64(min(entry.readSeq, UInt64(Int64.max)))
                try db.execute(
                    sql: "UPDATE conversation SET read_seq = max(read_seq, ?), read_seq_sent = max(read_seq_sent, ?) WHERE id = ?",
                    arguments: [read, read, id]
                )
                changed = try Self.recountIfMoved(id, in: db) || changed
            }
            for row in before where listed[row.server] == nil {
                try db.execute(
                    sql: "UPDATE conversation SET read_seq = max(read_seq, ?), read_seq_sent = max(read_seq_sent, ?) WHERE id = ?",
                    arguments: [row.last, row.last, row.id]
                )
                changed = try Self.recountIfMoved(row.id, in: db) || changed
            }
            return changed
        }) ?? false
        if changed { await publishAll() }
    }

    /// Recounts a conversation's unread messages; true when the count changed.
    private nonisolated static func recountIfMoved(_ id: Int64, in db: Database) throws -> Bool {
        let old = try db.int("SELECT unread_count FROM conversation WHERE id = ?", [id])
        try recountUnread(id, in: db)
        return try db.int("SELECT unread_count FROM conversation WHERE id = ?", [id]) != old
    }
}
