import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// A friend is account data: the server's friendships (`GET /v1/friends`, wire §8 "Friends"), kept
// in the store and read again at each connect, joined with this phone's active DMs. A chat deleted
// here keeps its friend at once, in the delete's own transaction, before the server's list is read
// again.
extension MessagesEngine {
    /// An old server (404) or a failed read leaves the stored list as it was.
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

    /// In a delete's transaction, before the chat goes: the other member of a DM both had accepted
    /// stays a friend. `waits`: the SQL that says DM `c` still waits for their accept.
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

// Each delete of a chat has its own id (`delete_id` in its `sync`, `cleared_by` in the settings
// record), and this phone keeps the ids it knows of by the chat's server id (`chat_delete`),
// whether or not it holds the chat. So a delete is applied once whatever way it comes, and a new
// delete is applied though its cutoff is the one already applied (a chat started again, then
// deleted on another phone at the same point).
extension MessagesEngine {
    /// True when the delete's id is new here and this phone already knew of an earlier delete of
    /// the chat: a phone from before this table learns the record's last delete as applied, so a
    /// chat it started again since stays. A delete with no id (an older sender's) only marks the
    /// chat as deleted, and is never new.
    ///
    /// Below the cutoff already applied it deletes nothing, and the other way it comes can carry a
    /// higher one (the record keeps the largest). So on a chat that is here and not deleted, its id
    /// is only marked (`notAppliedYet`) and is new again then, until a delete takes the chat
    /// (`settleDeletes`). An id with any other cutoff was seen, applied or not.
    @discardableResult
    nonisolated static func noteChatDelete(_ conversation: ID16, _ deleteID: String?, through: UInt64, in db: Database) throws -> Bool {
        let id = deleteID.flatMap(ID16.init(uuidString:))?.uuidString ?? ""
        let knewOne = try db.int("SELECT 1 FROM chat_delete WHERE conversation = ? LIMIT 1", [conversation.uuidString]) != nil
        let noted = try db.int("SELECT through FROM chat_delete WHERE conversation = ? AND delete_id = ?", [conversation.uuidString, id])
        let isNew = !id.isEmpty && knewOne && (noted ?? notAppliedYet) == notAppliedYet
        let isBelow = try isNew && db.int(
            "SELECT 1 FROM conversation WHERE server_id = ? AND state != ? AND cleared_seq > ?",
            [conversation.uuidString, StoredConversationState.deleted.rawValue, Int64(clamping: through)]
        ) != nil
        try db.execute(
            sql: "INSERT OR IGNORE INTO chat_delete (conversation, delete_id, through) VALUES (?, ?, ?)",
            arguments: [conversation.uuidString, id, isBelow ? notAppliedYet : Int64(clamping: through)]
        )
        guard !isBelow else { return false }
        try db.execute(
            sql: "UPDATE chat_delete SET through = max(through, ?) WHERE conversation = ? AND delete_id = ?",
            arguments: [Int64(clamping: through), conversation.uuidString, id]
        )
        return isNew
    }

    /// Below every cutoff, so it never counts as one, and an older Plain takes the id as seen.
    private nonisolated static let notAppliedYet: Int64 = -1

    /// In the write that deletes the chat here, whatever deleted it: the deletes that came before
    /// are done with it, so none takes the chat once it is started again.
    nonisolated static func settleDeletes(_ conversation: Int64, in db: Database) throws {
        try db.execute(
            sql: """
                UPDATE chat_delete SET through = c.cleared_seq FROM conversation c
                WHERE c.id = ? AND chat_delete.conversation = c.server_id AND chat_delete.through = ?
                """,
            arguments: [conversation, notAppliedYet]
        )
    }

    /// A chat this phone does not hold was deleted: the delete counts once the chat begins
    /// (`startPastDeletes`), and what waits for it goes now. True when something went.
    nonisolated static func noteDeleteOfAbsentChat(_ conversation: ID16, _ deleteID: String?, through: UInt64, in db: Database) throws -> Bool {
        try noteChatDelete(conversation, deleteID, through: through, in: db)
        // A help log this phone makes later is not this delete's to erase.
        if let deleteID { _ = try noteTeamHelpEraseSeen(deleteID, in: db) }
        return try dropWaiting(conversation, through: through, in: db)
    }

    /// The envelopes that wait go with the delete that covers them. Commits stay: the group is made
    /// of them.
    @discardableResult
    nonisolated static func dropWaiting(_ conversation: ID16, through: UInt64, in db: Database) throws -> Bool {
        try db.execute(
            sql: "DELETE FROM held_envelope WHERE conversation_server_id = ? AND seq <= ?", arguments: [conversation.uuidString, Int64(clamping: through)]
        )
        return db.changesCount > 0
    }

    /// The place up to which the account deleted the chat, whether or not it is here.
    nonisolated static func deletedThrough(_ conversation: ID16, in db: Database) throws -> UInt64 {
        let place = try db.int(
            "SELECT coalesce((SELECT cleared_seq FROM conversation WHERE server_id = ?1), (SELECT max(through) FROM chat_delete WHERE conversation = ?1), 0)",
            [conversation.uuidString]
        )
        return UInt64(max(0, place ?? 0))
    }

    /// Deleted words leave the store's log file too (storage S10.4). Not awaited: the delete is done
    /// without it, and a long read makes it wait.
    func wipeLog() {
        guard let store else { return }
        Task {
            for wait in FixedChoices.messagesLogWipeWaits {
                if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                if await store.wipeLog() { return }
            }
        }
    }

    /// In the write that makes a chat this phone did not hold: one the account deleted starts past
    /// the delete, so the record read again later does not delete the chat just started.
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
