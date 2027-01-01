import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// The empty chat's list-time repair (`m25.empty-chat-list-time`) on a phone upgraded from build
/// 2612161112.
///
/// `Fixtures/messages-tf2612161112.sqlite` was written by that build's own code (test names and
/// words only). Ana chats with Ben. Her only message to Cat is delivered, then deleted for her. She
/// opens a chat with Eve and makes a group she only renames. Offline, she writes her only message
/// to Dan and takes it back before it leaves. The migration runs inside the open.
@Suite struct ListTimeUpgradeTests {
    static let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/messages-tf2612161112.sqlite")
    static let pending = Int64(1) << 62

    private func copy() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "list-time-upgrade-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Self.fixture, to: folder.appending(path: "messages.sqlite"))
        return folder
    }

    /// Every table's rows as text, the migrations' own table aside. `skip` names the columns left
    /// out ("table.column"): the time the repair moves, and what m26.friends-and-deletes adds
    /// (empty here).
    private static let notCompared: Set<String> = [
        "conversation.last_activity_at", "team_send.server_at", "friend.account_id", "friend.handle",
        "chat_delete.conversation", "chat_delete.delete_id", "chat_delete.through",
        // m27's tables (its backfill notes every message to read for codes).
        "package_mention.key", "package_mention.message_id", "package_mention.conversation_id", "package_mention.sort_key",
        "package_mention_todo.message_id", "own_prekey.taken_at",
        // m30's.
        "attachment.whole_cut", "attachment.replaced", "upload_end.server_id",
        // m34's.
        "attachment.later", "attachment.object_n", "attachment.asked_at", "attachment.asks",
        "device_can.device_id", "device_can.account_id", "device_can.later", "device_can.told_at", "device_can.denied_at",
    ]

    private static func contents(_ db: Database, skip: Set<String> = []) throws -> [String: [String]] {
        var out: [String: [String]] = [:]
        let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name != 'grdb_migrations' ORDER BY name")
        for table in tables {
            let columns = try Row.fetchAll(db, sql: "PRAGMA table_info(\(table))").map { $0["name"] as String }.filter { !skip.contains("\(table).\($0)") }
            guard !columns.isEmpty else { continue }
            let list = columns.map { "quote(\"\($0)\")" }.joined(separator: " || '|' || ")
            out[table] = try String.fetchAll(db, sql: "SELECT \(list) FROM \(table) ORDER BY 1")
        }
        return out
    }

    /// A conversation's time by the rule (docs/state-rules.md, "Messages: list order"), worked out
    /// apart from the engine's SQL: its latest ordered message's server time (or its sent time when
    /// it has none), or, newer, its own messages on their way; with none (the group's own lines
    /// aside), when the chat was made.
    private static func expectedTimes(_ db: Database) throws -> [Int64: Int64] {
        var out: [Int64: Int64] = [:]
        for c in try Row.fetchAll(db, sql: "SELECT id, created_at FROM conversation") {
            let id: Int64 = c["id"]
            let rows = try Row.fetchAll(
                db, sql: "SELECT sort_key, sent_at, server_at FROM message WHERE conversation_id = ? AND kind != ?",
                arguments: [id, StoredMessageKind.system.rawValue]
            )
            var best: Int64 = 0
            if let last = rows.filter({ ($0["sort_key"] as Int64) < pending }).max(by: { ($0["sort_key"] as Int64) < ($1["sort_key"] as Int64) }) {
                best = (last["server_at"] as Int64?) ?? last["sent_at"]
            }
            for r in rows where (r["sort_key"] as Int64) >= pending { best = max(best, r["sent_at"]) }
            out[id] = best > 0 ? best : c["created_at"]
        }
        return out
    }

    private static func times(_ db: Database) throws -> [Int64: (list: Int64, made: Int64)] {
        try Dictionary(uniqueKeysWithValues: Row.fetchAll(db, sql: "SELECT id, last_activity_at, created_at FROM conversation").map {
            ($0["id"] as Int64, (list: $0["last_activity_at"] as Int64, made: $0["created_at"] as Int64))
        })
    }

    @Test func theUpgradeDatesEveryEmptyChatByWhenItWasMadeOnce() async throws {
        let folder = try copy()
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "messages.sqlite").path

        let old = try DatabasePool(path: path, label: "upgrade.before") { _ in }
        let before = try await old.read { db in
            (
                applied: try MessagesStore.migrator.appliedMigrations(db),
                contents: try Self.contents(db, skip: Self.notCompared),
                times: try Self.times(db),
                expected: try Self.expectedTimes(db),
                messages: try Int64.fetchAll(db, sql: "SELECT conversation_id FROM message WHERE kind != ?", arguments: [StoredMessageKind.system.rawValue])
            )
        }
        try old.close()
        // What the bug looked like: the two chats whose only message went (Cat's and Dan's) still
        // stand at that message's time. In order, the chats are Ben, Cat, Eve, the group and Dan.
        #expect(before.applied.last == "m24.plain-team")
        #expect(!before.applied.contains("m25.empty-chat-list-time"))
        #expect(before.times.count == 5, "\(before.times)")
        let empty = before.times.keys.filter { id in !before.messages.contains(id) }.sorted()
        #expect(empty.count == 4, "Cat's, Eve's, the group's and Dan's: \(before.times)")
        let wrong = before.times.filter { $0.value.list != before.expected[$0.key] }.keys.sorted()
        #expect(wrong.count == 2, "Cat's and Dan's: \(before.times)")
        for id in wrong {
            let t = try #require(before.times[id])
            #expect(t.list > t.made)
        }

        let store = try MessagesStore.open(directory: folder)
        let after = try await store.read { db in
            (
                applied: try MessagesStore.migrator.appliedMigrations(db),
                contents: try Self.contents(db, skip: Self.notCompared),
                all: try Self.contents(db),
                times: try Self.times(db),
                expected: try Self.expectedTimes(db),
                order: try Int64.fetchAll(db, sql: "SELECT id FROM conversation ORDER BY last_activity_at DESC, id DESC"),
                plan: try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT \(MessagesEngine.listTime("conversation.id")) FROM conversation").map { $0["detail"] as String }
            )
        }
        print("UPGRADE times before \(before.times), after \(after.times), order \(after.order)")

        #expect(after.applied == before.applied + ["m25.empty-chat-list-time", "m26.friends-and-deletes", "m27.package-mentions", "m28.reaction-evidence", "m29.queue-count", "m30.upload-parts", "m31.long-keeping", "m32.held-room", "m33.ask-again", "m34.awaited-photo"])
        // Cat's and Dan's go back to when they were made; the others stay.
        for (id, t) in after.times { #expect(t.list == after.expected[id], "chat \(id)") }
        for id in wrong { #expect(after.times[id]?.list == before.times[id]?.made, "chat \(id)") }
        for (id, t) in before.times where !wrong.contains(id) { #expect(after.times[id]?.list == t.list, "chat \(id) moved") }
        // Ben's chat, the only one with a message left, leads none of the empty ones made after it.
        #expect(after.order == [5, 4, 3, 2, 1])
        #expect(after.order == after.times.sorted { $0.value.list == $1.value.list ? $0.key > $1.key : $0.value.list > $1.value.list }.map(\.key))
        var contents = after.contents
        contents["engine_value"]?.removeAll { $0.hasPrefix("'queue.count'") }  // m29's
        #expect(contents == before.contents)
        // No scan of every message.
        #expect(after.plan.contains { $0.contains("message_on_conversation_sort") }, "\(after.plan)")
        #expect(!after.plan.contains { $0.hasPrefix("SCAN m") || $0 == "SCAN message" }, "\(after.plan)")
        store.close()

        let again = try MessagesStore.open(directory: folder)
        let second = try await again.read { db in try Self.contents(db) }
        again.close()
        #expect(second == after.all)
    }
}
