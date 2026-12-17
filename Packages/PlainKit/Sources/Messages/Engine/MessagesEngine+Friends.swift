import Foundation
import MessagesCore
import PlainSQLite

// A friend is account data (owner: user data follows the account across reinstall and new
// phones). The friends list was the peers of this phone's active DMs, so deleting a chat turned a
// friend into "Add @x" in New Message, and a new phone knew only the friends whose chats it held
// (docs/feedback.md, lead 2026-12-16). Now it is the server's friendships (`GET /v1/friends`, api
// §8 "Friends"), kept in the store (`friend`) and read again with the account's data at each
// connect, joined with this phone's active DMs. A chat deleted here keeps its friend at once, in
// the delete's own transaction, before the server's list is read again.
extension MessagesEngine {
    /// Reads the account's friends from the server and keeps them. A server from before the list
    /// (404) or a failed read leaves the stored list as it was.
    func syncFriends() async {
        guard let s = scope, let token = s.token, let startStore = s.store else { return }
        let answer: Wire.FriendsResponse
        do { answer = try await api.call("GET", "/v1/friends", token: token) } catch {
            handleSessionError(error, token: token)
            return
        }
        guard s.live, s.token == token, let writeStore = s.store, startStore.sameLease(writeStore) else { return }
        let me = s.own?.account
        let list = answer.friends.filter { $0.accountID != me }.map { (account: $0.accountID.uuidString, handle: $0.handle) }
        let changed = await writeStore.attempt("messages.syncFriends") { db -> Bool in
            let before = try Row.fetchAll(db, sql: "SELECT account_id, handle FROM friend ORDER BY account_id")
                .map { "\($0["account_id"] as String) \($0["handle"] as String)" }
            try db.execute(sql: "DELETE FROM friend")
            for friend in list {
                try db.execute(sql: "INSERT OR REPLACE INTO friend (account_id, handle) VALUES (?, ?)", arguments: [friend.account, friend.handle])
            }
            return before != list.sorted { $0.account < $1.account }.map { "\($0.account) \($0.handle)" }
        } ?? false
        if changed { await publishAll() }
    }

    /// In a delete's transaction, before the chat goes: the other member of a DM this account and
    /// they had both accepted stays a friend (`waits`: the SQL that says the DM still waits for
    /// their accept, over `c`).
    nonisolated static func keepFriend(of conversation: Int64, waits: String, in db: Database) throws {
        try db.execute(
            sql: """
                INSERT OR IGNORE INTO friend (account_id, handle)
                SELECT p.account_id, p.handle FROM conversation c JOIN contact p ON p.id = c.peer_contact_id
                WHERE c.id = ? AND c.kind = 0 AND c.state = 0 AND p.handle IS NOT NULL AND p.handle != '' AND NOT \(waits)
                """,
            arguments: [conversation]
        )
    }
}

// A delete is account data too. Each delete of a chat has its own id (`delete_id` in its `sync`,
// `cleared_by` in the settings record, review r28), and this phone keeps the ids it knows of, by
// the chat's server id (`chat_delete`), whether or not it holds the chat. So a delete is applied
// once whatever way it comes (record or sync, in either order), a new delete is applied though its
// cutoff is the one already applied (a chat started again, then deleted on another phone at the
// same point: Codex, 2026-12-16), and a chat the account deleted is known as one on a phone that
// never held it (a new phone: the help chat started again there waits for no welcome).
extension MessagesEngine {
    /// Notes a delete of `conversation` through `through`; true when its id is new here and this
    /// phone already knew of an earlier delete of the chat (so it knows which deletes it applied:
    /// a phone from before this table learns the record's last delete as applied, and a chat it
    /// started again since stays: Codex, 2026-12-17). A delete with no id (an older sender's) only
    /// marks the chat as one the account deleted, and is never new.
    @discardableResult
    nonisolated static func noteChatDelete(_ conversation: ID16, _ deleteID: String?, through: UInt64, in db: Database) throws -> Bool {
        let id = deleteID.flatMap(ID16.init(uuidString:))?.uuidString ?? ""
        let knewOne = try db.int("SELECT 1 FROM chat_delete WHERE conversation = ? LIMIT 1", [conversation.uuidString]) != nil
        try db.execute(
            sql: "INSERT OR IGNORE INTO chat_delete (conversation, delete_id, through) VALUES (?, ?, ?)",
            arguments: [conversation.uuidString, id, Int64(clamping: through)]
        )
        let fresh = !id.isEmpty && db.changesCount > 0 && knewOne
        try db.execute(
            sql: "UPDATE chat_delete SET through = max(through, ?) WHERE conversation = ? AND delete_id = ?",
            arguments: [Int64(clamping: through), conversation.uuidString, id]
        )
        return fresh
    }

    /// In the write that makes a DM this phone did not hold: a chat the account deleted starts
    /// past the delete, as on the phone that deleted it, so the record read again later does not
    /// delete the chat just started (a new phone, New Message).
    nonisolated static func startPastDeletes(_ conversation: ID16, in db: Database) throws {
        try db.execute(
            sql: """
                UPDATE conversation SET cleared_seq = max(cleared_seq, coalesce(
                  (SELECT max(through) FROM chat_delete WHERE conversation = ?), 0))
                WHERE server_id = ?
                """,
            arguments: [conversation.uuidString, conversation.uuidString]
        )
    }
}
