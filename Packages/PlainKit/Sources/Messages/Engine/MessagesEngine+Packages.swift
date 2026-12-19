import BrowserCore
import Foundation
import MessagesCore
import PerfSignposts
import PlainSQLite

// Where a package was mentioned (docs/research/tracking-codes.md §8.2): every message of every
// chat that holds a tracking code, by the code's key. A local index on this device, never synced:
// each device finds it in its own messages. Read like the gallery's addresses: messages wait in
// `package_mention_todo` (a trigger notes them as they are written or edited), and a pass reads
// them a batch at a time, while Plain is in front and before a package's mentions are listed.

/// A message that mentions a package.
public struct PackageMention: Hashable, Sendable {
    /// The chat (its server id) and the message (its client id).
    public var conversationID: String
    public var messageID: String
    public var sentAt: Date
    public var isOwn: Bool
    public var senderName: String?

    public init(conversationID: String, messageID: String, sentAt: Date, isOwn: Bool, senderName: String?) {
        self.conversationID = conversationID
        self.messageID = messageID
        self.sentAt = sentAt
        self.isOwn = isOwn
        self.senderName = senderName
    }
}

extension MessagesEngine {
    /// Messages the mention finder reads in one transaction.
    nonisolated static let packageMentionBatch = 200
    /// Mentions a package lists at most (newest first).
    nonisolated static let packageMentionsShown = 50

    /// `m27.package-mentions`. A message is noted only when its words hold six digits, spaced or
    /// not as codes are written (every code Plain knows has them), so most messages never wait.
    nonisolated static let packageMentionSchema = """
        CREATE TABLE package_mention (
          key TEXT NOT NULL,
          message_id INTEGER NOT NULL REFERENCES message(id) ON DELETE CASCADE,
          conversation_id INTEGER NOT NULL,
          sort_key INTEGER NOT NULL,
          PRIMARY KEY (key, message_id)
        ) WITHOUT ROWID;
        CREATE INDEX package_mention_on_message ON package_mention(message_id);
        CREATE TABLE package_mention_todo (
          message_id INTEGER PRIMARY KEY REFERENCES message(id) ON DELETE CASCADE
        );
        CREATE TRIGGER package_mention_ai AFTER INSERT ON message
          WHEN new.state != 4 AND new.body GLOB '*[0-9]*[0-9]*[0-9]*[0-9]*[0-9]*[0-9]*'
        BEGIN
          INSERT OR IGNORE INTO package_mention_todo (message_id) VALUES (new.id);
        END;
        CREATE TRIGGER package_mention_au AFTER UPDATE OF body, state, sort_key ON message
        BEGIN
          DELETE FROM package_mention WHERE message_id = new.id;
          INSERT OR IGNORE INTO package_mention_todo (message_id)
            SELECT new.id WHERE new.state != 4 AND new.body GLOB '*[0-9]*[0-9]*[0-9]*[0-9]*[0-9]*[0-9]*';
        END;
        INSERT INTO package_mention_todo (message_id)
          SELECT id FROM message WHERE state != 4 AND body GLOB '*[0-9]*[0-9]*[0-9]*[0-9]*[0-9]*[0-9]*';
        """

    /// Reads up to `limit` waiting messages; returns how many it read.
    @discardableResult
    nonisolated static func findPackageMentions(limit: Int = packageMentionBatch, in db: Database) throws -> Int {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT t.message_id, m.conversation_id, m.sort_key, m.state, m.body
                FROM package_mention_todo t JOIN message m ON m.id = t.message_id LIMIT ?
                """,
            arguments: [Int64(limit)]
        )
        for r in rows {
            let id: Int64 = r["message_id"]
            try db.execute(sql: "DELETE FROM package_mention_todo WHERE message_id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM package_mention WHERE message_id = ?", arguments: [id])
            guard (r["state"] as Int64) != StoredMessageState.unsent.rawValue, let body = r["body"] as String? else { continue }
            for key in Set(PackageCodes.indexable(body).map(\.key)) {
                try db.execute(
                    sql: "INSERT OR IGNORE INTO package_mention (key, message_id, conversation_id, sort_key) VALUES (?, ?, ?, ?)",
                    arguments: [key, id, r["conversation_id"] as Int64, r["sort_key"] as Int64]
                )
            }
        }
        // A todo row whose message went meanwhile cascades away.
        return rows.count
    }

    /// The messages that mention `key`, newest first, only where Messages itself shows them: an
    /// accepted chat (no request, none waiting), an author not blocked, no hidden message, and no
    /// media in a chat that hides media (the list would say where each is). `waits` is the
    /// engine's request test (`waitsSQL`).
    nonisolated static func packageMentions(key: String, me: String, waits: String, in db: Database) throws -> [PackageMention] {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT m.client_id, m.sent_at, c.server_id, a.account_id, a.display_name, a.handle
                FROM package_mention p
                JOIN message m ON m.id = p.message_id
                JOIN conversation c ON c.id = p.conversation_id
                JOIN contact a ON a.id = m.author_id
                WHERE p.key = ? AND m.state != ? AND c.state = ? AND NOT \(waits)
                  AND NOT EXISTS (SELECT 1 FROM block b WHERE b.account_id = a.account_id)
                  AND NOT (c.hides_media = 1 AND m.kind != ?)
                ORDER BY m.sent_at DESC, m.id DESC
                """,
            arguments: [key, StoredMessageState.unsent.rawValue, StoredConversationState.active.rawValue, StoredMessageKind.text.rawValue]
        )
        let marks = Set(try Row.fetchAll(db, sql: "SELECT conversation, message FROM hidden_mark").map {
            (($0["conversation"] as String).lowercased() + "/" + ($0["message"] as String).lowercased())
        })
        let visible: [PackageMention] = rows.compactMap { r in
            guard let blob = r["client_id"] as Data?, let client = ID16(blob: blob), let chat = r["server_id"] as String?,
                  !marks.contains(chat.lowercased() + "/" + client.uuidString.lowercased())
            else { return nil }
            let account: String = r["account_id"]
            let name = (r["display_name"] as String?) ?? (r["handle"] as String?)
            return PackageMention(
                conversationID: chat, messageID: client.uuidString, sentAt: Date(timeIntervalSince1970: Double(r["sent_at"] as Int64) / 1000),
                isOwn: account == me, senderName: name
            )
        }
        // Hidden ones out first, then the newest few.
        return Array(visible.prefix(packageMentionsShown))
    }

    /// Every waiting message read, then the mentions of `key`. Off the main thread, in batches.
    func packageMentions(key: String) async -> [PackageMention] {
        guard let store, let own else { return [] }
        let interval = Signposts.signposter.beginInterval(Signposts.packageMentions)
        defer { Signposts.signposter.endInterval(Signposts.packageMentions, interval) }
        while let read = await store.attempt("messages.packageMentions", { db in try Self.findPackageMentions(in: db) }), read > 0 {}
        let me = own.account.uuidString
        let waits = waitsSQL()
        return await store.attempt("messages.packageMentionsRead") { db in try Self.packageMentions(key: key, me: me, waits: waits, in: db) } ?? []
    }

    /// The waiting messages, a batch at a time with a pause between, while Plain is in front.
    func findPackageMentionsInBackground() async {
        guard !packageMentionsRunning else { return }
        packageMentionsRunning = true
        defer { packageMentionsRunning = false }
        while active, let store {
            guard let read = await store.attempt("messages.packageMentionsBackground", { db in try Self.findPackageMentions(in: db) }), read > 0
            else { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }
}
