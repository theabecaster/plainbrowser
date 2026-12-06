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
        // The last batch's acknowledgement, if its answer was lost: no new row would repeat it.
        await ackCommitted()
        await requeueUnanswered()
        if let pushToken, pushSentKey != pushKey(pushToken.token, sandbox: pushToken.sandbox) {
            await registerPushToken(pushToken.token, sandbox: pushToken.sandbox)
        }
        await resendReadPositions()
        await refreshUnread()
        // Reports that waited for the network go now (review package 4).
        await flushReports()
        // Notification replies that waited for their conversation become its draft (review N3).
        await adoptWaitingReplies()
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
    /// (storage S6.12): the listed conversations' `read_seq`, and the account's read position in
    /// every conversation (`reads`), so what another device read while this one was away is read
    /// here too. Positions only grow, so an older summary never brings back what was read.
    func refreshUnread() async {
        guard let store, let token else { return }
        let summary: Wire.UnreadSummary
        do { summary = try await api.call("GET", "/v1/unread", token: token) } catch {
            handleSessionError(error)
            return
        }
        let positions = summary.conversations.map { ($0.id, $0.readSeq) } + (summary.reads ?? []).map { ($0.id, $0.seq) }
        guard !positions.isEmpty else { return }
        let changed = (try? await store.write { db -> Bool in
            var changed = false
            for (conversation, seq) in positions {
                guard seq > 0, let id = try db.conversationRowID(conversation) else { continue }
                let read = Int64(min(seq, UInt64(Int64.max)))
                try db.execute(
                    sql: "UPDATE conversation SET read_seq = max(read_seq, ?), read_seq_sent = max(read_seq_sent, ?) WHERE id = ?",
                    arguments: [read, read, id]
                )
                changed = try Self.recountIfMoved(id, in: db) || changed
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
