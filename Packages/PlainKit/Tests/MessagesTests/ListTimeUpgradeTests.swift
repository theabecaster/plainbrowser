import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// The empty chat's list-time repair (`m25.empty-chat-list-time`) on a phone UPGRADED from the
/// TestFlight build before it (tf/2612161112), not only on fresh data.
///
/// The fixture `Fixtures/messages-tf2612161112.sqlite` was written by that build's own code: a
/// throwaway test on a checkout of the tag (never committed) ran its scripted server and engine
/// with Ana's store on disk. Ana chats with Ben; her only message to Cat is delivered, then
/// deleted for her; she opens a chat with Eve and makes a group she only renames; then, offline,
/// writes her only message to Dan and takes it back before it leaves. That store (checkpointed,
/// `VACUUM INTO`; test names and words only) is the fixture. Here the current code opens it as a
/// phone would after the update: the migration runs inside the open.
@Suite struct ListTimeUpgradeTests {
    static let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/messages-tf2612161112.sqlite")
    static let pending = Int64(1) << 62

    /// A copy of the fixture in a folder of its own (the store's directory).
    private func copy() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "list-time-upgrade-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Self.fixture, to: folder.appending(path: "messages.sqlite"))
        return folder
    }

    /// Every table's rows, as text, by table (the migrations' own table aside): what the upgrade
    /// must leave alone, apart from the columns named in `skip` ("table.column").
    /// Left out of the before-and-after comparison: the time the repair moves, and what
    /// m26.friends-and-deletes adds (new, and empty here).
    private static let notCompared: Set<String> = [
        "conversation.last_activity_at", "team_send.server_at", "friend.account_id", "friend.handle",
        "chat_delete.conversation", "chat_delete.delete_id", "chat_delete.through",
        // m27's tables, new in the update (its backfill notes every message to read for codes).
        "package_mention.key", "package_mention.message_id", "package_mention.conversation_id", "package_mention.sort_key",
        "package_mention_todo.message_id",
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
    /// here from the stored messages, apart from the engine's SQL: its latest ordered message's
    /// server time (or its sent time when it has none), or, newer, its own messages on their way
    /// at the time they were sent; none (the group's own lines aside): when the chat was made.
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

        // As the previous build left it.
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
        // The fixture is what the bug looked like: the previous build's migrations, five chats
        // (Ben, Cat, Eve, the group, Dan, in that order; ids as the old build wrote them), and
        // the two whose only message went still at that gone message's time, past when they
        // were made, while the rule says when they were made.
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

        // The update: the current store opens it, the migration inside the open.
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

        // Ran once, after the old ones.
        #expect(after.applied == before.applied + ["m25.empty-chat-list-time", "m26.friends-and-deletes", "m27.package-mentions", "m28.reaction-evidence"])
        // Every chat by the rule: Cat's and Dan's back to when they were made; the others as
        // they were (Ben's by its last message, Eve's and the group's when they were made).
        for (id, t) in after.times { #expect(t.list == after.expected[id], "chat \(id)") }
        for id in wrong { #expect(after.times[id]?.list == before.times[id]?.made, "chat \(id)") }
        for (id, t) in before.times where !wrong.contains(id) { #expect(after.times[id]?.list == t.list, "chat \(id) moved") }
        // The list's order is the times' order: Ben's chat, with the only message left, leads
        // none of the empty ones made after it.
        #expect(after.order == [5, 4, 3, 2, 1])
        #expect(after.order == after.times.sorted { $0.value.list == $1.value.list ? $0.key > $1.key : $0.value.list > $1.value.list }.map(\.key))
        // Every other row and column is as it was.
        #expect(after.contents == before.contents)
        // Read from the message index, conversation by conversation: no scan of every message.
        #expect(after.plan.contains { $0.contains("message_on_conversation_sort") }, "\(after.plan)")
        #expect(!after.plan.contains { $0.hasPrefix("SCAN m") || $0 == "SCAN message" }, "\(after.plan)")
        store.close()

        // A second open changes nothing.
        let again = try MessagesStore.open(directory: folder)
        let second = try await again.read { db in try Self.contents(db) }
        again.close()
        #expect(second == after.all)
    }
}
