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

    /// `m27.package-mentions`. A message is noted only when its words hold six digits in a row
    /// (every code Plain knows has them), so most messages never wait.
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
          WHEN new.state != 4 AND new.body GLOB '*[0-9][0-9][0-9][0-9][0-9][0-9]*'
        BEGIN
          INSERT OR IGNORE INTO package_mention_todo (message_id) VALUES (new.id);
        END;
        CREATE TRIGGER package_mention_au AFTER UPDATE OF body, state, sort_key ON message
        BEGIN
          DELETE FROM package_mention WHERE message_id = new.id;
          INSERT OR IGNORE INTO package_mention_todo (message_id)
            SELECT new.id WHERE new.state != 4 AND new.body GLOB '*[0-9][0-9][0-9][0-9][0-9][0-9]*';
        END;
        INSERT INTO package_mention_todo (message_id)
          SELECT id FROM message WHERE state != 4 AND body GLOB '*[0-9][0-9][0-9][0-9][0-9][0-9]*';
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

    /// The messages that mention `key`, newest first; hidden messages are left out (the list
    /// would say where a hidden message is).
    nonisolated static func packageMentions(key: String, me: String, in db: Database) throws -> [PackageMention] {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT m.client_id, m.sent_at, c.server_id, a.account_id, a.display_name, a.handle
                FROM package_mention p
                JOIN message m ON m.id = p.message_id
                JOIN conversation c ON c.id = p.conversation_id
                JOIN contact a ON a.id = m.author_id
                WHERE p.key = ? AND m.state != 4
                ORDER BY p.sort_key DESC LIMIT ?
                """,
            arguments: [key, Int64(packageMentionsShown)]
        )
        let marks = Set(try Row.fetchAll(db, sql: "SELECT conversation, message FROM hidden_mark").map {
            (($0["conversation"] as String).lowercased() + "/" + ($0["message"] as String).lowercased())
        })
        return rows.compactMap { r in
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
    }

    /// Every waiting message read, then the mentions of `key`. Off the main thread, in batches.
    func packageMentions(key: String) async -> [PackageMention] {
        guard let store, let own else { return [] }
        let interval = Signposts.signposter.beginInterval(Signposts.packageMentions)
        defer { Signposts.signposter.endInterval(Signposts.packageMentions, interval) }
        while let read = await store.attempt("messages.packageMentions", { db in try Self.findPackageMentions(in: db) }), read > 0 {}
        let me = own.account.uuidString
        return await store.attempt("messages.packageMentionsRead") { db in try Self.packageMentions(key: key, me: me, in: db) } ?? []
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

// MARK: Live status (docs/messages-api.md §16b)

extension MessagesEngine {
    /// `POST /v1/packages/status` with the session (bound or not). Codes travel only in the body.
    /// The server's `tracking_url` is not read: the app tracks with its own carrier table.
    func packageStatus(_ requests: [PackageStatusRequest]) async throws -> [PackageStatusAnswer] {
        guard !requests.isEmpty else { return [] }
        let body = PackageStatusBody.status(requests)
        return try await withSession {
            do {
                let data = try await authed { token throws(APIError) in
                    let request = try await self.api.request("POST", "/v1/packages/status", token: token, body: body)
                    return try await self.api.send(request).0
                }
                do { return try PackageStatusDecoder.decode(data, now: Date()) } catch {
                    throw MessagesError.server(code: "decode")
                }
            } catch let error as MessagesError {
                throw error
            } catch { throw surfaced(error) }
        }
    }

    /// `POST /v1/packages/forget`: true once the server took it (204). Signed out, or no answer:
    /// false, and the store keeps it owed.
    func packageForget(_ keys: [String]) async -> Bool {
        guard !keys.isEmpty else { return true }
        let body = PackageStatusBody.forget(keys)
        return await withSession(orElse: false) {
            do {
                try await authed { token throws(APIError) in
                    let request = try await self.api.request("POST", "/v1/packages/forget", token: token, body: body)
                    _ = try await self.api.send(request)
                }
                return true
            } catch {
                return false
            }
        }
    }
}
