import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// An unsent message is settled by the server's answer or by its own copy (docs/messages-storage.md
// S6.15): a small record keeps its place until then.
extension MessagesEngine {
    /// Ids, flags and a time, never words or names.
    struct UnansweredSend: Codable, Equatable, Sendable {
        let client: String
        let conversation: String
        let countdown: Bool
        /// Its message was unsent and is gone here: its copy brings the unsend, not the message.
        var unsent = false
        /// When a try without an answer was last known (ms).
        let at: UInt64
        /// The device ids its tries went under: a copy names one of them, or today's.
        var devices: [String]?
    }

    nonisolated static let unansweredSendsKey = "outbox.unanswered"

    /// A value that does not read, or has another form, is an empty list: sending and receiving
    /// never wait for it.
    nonisolated static func unansweredSends(in db: Database) throws -> [UnansweredSend] {
        guard let data = try db.engineValue(unansweredSendsKey) else { return [] }
        guard let list = try? JSONDecoder().decode([UnansweredSend].self, from: data), list.allSatisfy({ $0.at <= UInt64(Int64.max) }) else { return [] }
        return list
    }

    /// Oldest first. Past the limit the oldest one not unsent goes first; when all are unsent, the
    /// oldest of them. None is kept longer than a copy may take.
    nonisolated static func trimmedUnansweredSends(_ list: [UnansweredSend], nowMs: UInt64) -> [UnansweredSend] {
        var kept = list.filter { max(nowMs, $0.at) - min(nowMs, $0.at) <= MessagesRules.replayRecordTTLMs }
        while kept.count > FixedChoices.messagesUnansweredSends {
            kept.remove(at: kept.firstIndex { !$0.unsent } ?? 0)
        }
        return kept
    }

    private nonisolated static func keepUnansweredSends(_ list: [UnansweredSend], in db: Database) throws {
        try db.setEngineValue(unansweredSendsKey, list.isEmpty ? nil : try JSONEncoder().encode(list))
    }

    /// In the transaction that stores a refusal. An item read as `sealed` had a try before this one
    /// whose answer is not known, a try cut off by the end of the app included.
    nonisolated static func noteUnanswered(_ item: OutboxItem, nowMs: UInt64, in db: Database) throws {
        guard item.kind == .message, item.state == .sealed else { return }
        try noteUnanswered(sql: "o.id = ? AND o.client_id = ?", [item.id, item.clientID.bytes], nowMs: nowMs, in: db)
    }

    /// Before every bundle goes with the device id that sealed it: a copy of one may still come.
    nonisolated static func noteUnansweredBundles(nowMs: UInt64, in db: Database) throws {
        try noteUnanswered(sql: "o.state = 2 OR (o.state = 3 AND o.last_error = 'no_answer' AND o.bundle IS NOT NULL)", [], nowMs: nowMs, in: db)
    }

    private nonisolated static func noteUnanswered(sql condition: String, _ arguments: StatementArguments, nowMs: UInt64, in db: Database) throws {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT o.client_id, o.content, c.server_id, m.state FROM outbox o
                JOIN message m ON m.id = o.message_id JOIN conversation c ON c.id = o.conversation_id
                WHERE o.kind = 0 AND m.client_id = o.client_id AND m.seq IS NULL AND (\(condition)) ORDER BY o.id
                """,
            arguments: arguments
        )
        guard !rows.isEmpty else { return }
        let device = try String.fetchOne(db, sql: "SELECT device_id FROM account WHERE id = 1")
        var list = try unansweredSends(in: db)
        for row in rows {
            guard let client = ID16(blob: row["client_id"] as Data)?.uuidString else { continue }
            let content = try? JSONDecoder().decode(OutboxContent.self, from: row["content"] as Data)
            var devices = Set([device].compactMap(\.self))
            for earlier in list where earlier.client == client { devices.formUnion(earlier.devices ?? []) }
            list.removeAll { $0.client == client }
            list.append(UnansweredSend(
                client: client, conversation: row["server_id"], countdown: content?.countdownStart != nil,
                unsent: (row["state"] as Int64) == StoredMessageState.unsent.rawValue, at: nowMs, devices: devices.sorted()
            ))
        }
        try keepUnansweredSends(trimmedUnansweredSends(list, nowMs: nowMs), in: db)
    }

    /// In the transaction that unsends it. Nothing when every try was answered.
    nonisolated static func markUnansweredUnsent(_ client: ID16, in db: Database) throws {
        var list = try unansweredSends(in: db)
        guard let i = list.firstIndex(where: { $0.client == client.uuidString }) else { return }
        list[i].unsent = true
        try keepUnansweredSends(list, in: db)
    }

    /// The server answered, or its message was deleted (then one already unsent waits on for its
    /// copy).
    nonisolated static func dropUnanswered(_ client: ID16, answered: Bool, in db: Database) throws {
        let list = try unansweredSends(in: db)
        let left = list.filter { $0.client != client.uuidString || ($0.unsent && !answered) }
        if left.count != list.count { try keepUnansweredSends(left, in: db) }
    }

    /// Unsent and waiting for its copy: nothing else may bring its words back.
    nonisolated static func isUnansweredUnsent(_ client: ID16, in db: Database) throws -> Bool {
        try unansweredSends(in: db).contains { $0.unsent && $0.client == client.uuidString }
    }

    /// Its own copy is here: the record, which goes.
    nonisolated static func takeUnanswered(_ client: ID16, in db: Database) throws -> UnansweredSend? {
        var list = try unansweredSends(in: db)
        guard let i = list.firstIndex(where: { $0.client == client.uuidString }) else { return nil }
        let taken = list.remove(at: i)
        try keepUnansweredSends(list, in: db)
        return taken
    }

    /// The chat is deleted here, and nothing of it is sent any more (limit L3). The keys keep a
    /// copy that still comes from bringing a message back.
    nonisolated static func dropUnanswered(conversation: ID16, in db: Database) throws {
        let list = try unansweredSends(in: db)
        let gone = list.filter { $0.conversation == conversation.uuidString }
        guard !gone.isEmpty else { return }
        for send in gone {
            guard let client = ID16(uuidString: send.client) else { continue }
            // Nil: today's id, which a try still on its way may carry.
            for device in (send.devices ?? []) + [nil] as [String?] {
                try db.execute(
                    sql: """
                        INSERT OR IGNORE INTO replay (sender_account, sender_device, client_id, sent_at)
                        SELECT account_id, coalesce(?, device_id), ?, ? FROM account WHERE id = 1
                        """,
                    arguments: [device, client.bytes, Int64(send.at)]
                )
            }
        }
        try keepUnansweredSends(list.filter { $0.conversation != conversation.uuidString }, in: db)
    }

    /// Records whose copy can no longer come.
    nonisolated static func expireUnansweredSends(nowMs: UInt64, in db: Database) throws {
        let list = try unansweredSends(in: db)
        let left = trimmedUnansweredSends(list, nowMs: nowMs)
        if left != list { try keepUnansweredSends(left, in: db) }
    }

    /// Whether the envelope was applied before. The copy of an unsent message still waited for has
    /// its key already, and is not a repeat.
    nonisolated static func isReplayed(account: String, device: String, client: Data, in db: Database) throws -> Bool {
        guard try db.int(
            "SELECT 1 FROM replay WHERE sender_account = ? AND sender_device = ? AND client_id = ?", [account, device, client]
        ) != nil else { return false }
        guard let id = ID16(blob: client) else { return true }
        return try !isUnansweredUnsent(id, in: db)
    }
}
