import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// The list-time repairs (`m15.list-time`, `m16.unsent-list-time`) on a phone UPGRADED from the
/// TestFlight build before them (tf/2612092337), not only on fresh data.
///
/// The fixture `Fixtures/messages-tf2612092337.sqlite` was written by that build's own code: a
/// throwaway test on a checkout of the tag (scratchpad, never committed) ran its scripted server
/// and engine: Ana chats with Ben, Cat and Dan (her last message to Dan unsent a minute after
/// she sent it), opens an empty chat with Eve and makes a group she only renames; an hour later
/// her new phone restores everything from the history log (each chat dated by the restore, Dan's
/// "Message unsent" placeholder carrying the unsend's server time), then, offline, writes to Ben
/// (a message on its way). That phone's store file is the fixture (checkpointed and vacuumed;
/// test names and words only). Here the current code opens it as a phone would after the update:
/// migrations from m15 run inside the open.
@Suite struct ListTimeUpgradeTests {
    static let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/messages-tf2612092337.sqlite")
    static let pending = Int64(1) << 62

    /// A copy of the fixture in a folder of its own (the store's directory).
    private func copy() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "list-time-upgrade-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Self.fixture, to: folder.appending(path: "messages.sqlite"))
        return folder
    }

    /// Every table's rows, as text, by table (the migrations' own table aside): what an upgrade
    /// must leave alone, apart from the columns named in `skip` ("table.column").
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
    /// server time (a restored "Message unsent" placeholder proven to carry its unsend's time, by
    /// a later message the server took more than a minute before that time: its own time), or
    /// newer, its own messages on their way at the time they were sent; none: when the chat was
    /// made.
    private static func expectedTimes(_ db: Database) throws -> [Int64: Int64] {
        var out: [Int64: Int64] = [:]
        for c in try Row.fetchAll(db, sql: "SELECT id, created_at FROM conversation") {
            let id: Int64 = c["id"]
            let rows = try Row.fetchAll(
                db, sql: """
                    SELECT seq, sort_key, sent_at, server_at, state, author_device, membership_version, kind, snapshot_seq, last_effect_seq, mentions
                    FROM message WHERE conversation_id = ? AND kind != 3
                    """,
                arguments: [id]
            )
            var best: Int64 = 0
            if let last = rows.filter({ ($0["sort_key"] as Int64) < pending }).max(by: { ($0["sort_key"] as Int64) < ($1["sort_key"] as Int64) }) {
                let looksPlaceholder = (last["state"] as Int64) == 4 && (last["author_device"] as String?) == nil
                    && (last["membership_version"] as Int64) == 0 && (last["kind"] as Int64) == 0 && (last["snapshot_seq"] as Int64) == 0
                    && (last["last_effect_seq"] as Int64) == 0 && (last["mentions"] as String?) == nil
                let at = last["server_at"] as Int64?
                let proven = looksPlaceholder && at.map { at in
                    rows.contains { r in
                        (r["seq"] as Int64?).map { $0 > (last["seq"] as Int64? ?? .max) } == true && (r["author_device"] as String?) != nil
                            && (r["server_at"] as Int64?).map { $0 + 60_000 < at } == true
                    }
                } == true
                best = proven ? last["sent_at"] : (at ?? last["sent_at"])
            }
            for r in rows where (r["sort_key"] as Int64) >= pending { best = max(best, r["sent_at"]) }
            out[id] = best > 0 ? best : c["created_at"]
        }
        return out
    }

    @Test func theUpgradeDatesEveryChatByItsMessagesOnce() async throws {
        let folder = try copy()
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "messages.sqlite").path

        // As the previous build left it.
        let old = try DatabasePool(path: path, label: "upgrade.before") { _ in }
        let before = try await old.read { db in
            (
                applied: try MessagesStore.migrator.appliedMigrations(db),
                contents: try Self.contents(db, skip: ["conversation.last_activity_at", "message.server_at"]),
                times: try Dictionary(uniqueKeysWithValues: Row.fetchAll(db, sql: "SELECT id, last_activity_at, created_at FROM conversation").map {
                    ($0["id"] as Int64, (list: $0["last_activity_at"] as Int64, made: $0["created_at"] as Int64))
                }),
                serverTimes: try Row.fetchAll(db, sql: "SELECT id, server_at, state, author_device, membership_version FROM message").map {
                    (id: $0["id"] as Int64, at: $0["server_at"] as Int64?, placeholder: ($0["state"] as Int64) == 4 && ($0["author_device"] as String?) == nil
                        && ($0["membership_version"] as Int64) == 0)
                },
                words: try String.fetchAll(db, sql: "SELECT body FROM message WHERE body IS NOT NULL ORDER BY id")
            )
        }
        try old.close()
        // The fixture is what the bug looked like: the previous build's migrations, every chat
        // dated by the restore (at or after its creation, which is the restore too), a placeholder
        // with a server time, a message on its way, and an empty chat.
        #expect(before.applied.last == "m14.mentions")
        #expect(!before.applied.contains("m15.list-time"))
        #expect(before.times.count == 5, "\(before.times)")
        #expect(before.times[2]?.list == before.times[2]?.made, "Dan's chat dated by the restore")
        #expect(before.serverTimes.contains { $0.placeholder && $0.at != nil })
        #expect(before.words.contains("on its way"))

        // The update: the current store opens it, migrations inside the open.
        let started = ContinuousClock.now
        let store = try MessagesStore.open(directory: folder)
        let openTook = ContinuousClock.now - started
        let after = try await store.read { db in
            (
                applied: try MessagesStore.migrator.appliedMigrations(db),
                contents: try Self.contents(db, skip: ["conversation.last_activity_at", "message.server_at"]),
                all: try Self.contents(db),
                times: try Dictionary(uniqueKeysWithValues: Row.fetchAll(db, sql: "SELECT id, last_activity_at FROM conversation").map {
                    ($0["id"] as Int64, $0["last_activity_at"] as Int64)
                }),
                expected: try Self.expectedTimes(db),
                order: try Int64.fetchAll(db, sql: "SELECT id FROM conversation ORDER BY last_activity_at DESC, id DESC"),
                serverTimes: try Row.fetchAll(db, sql: "SELECT id, server_at FROM message").map { (id: $0["id"] as Int64, at: $0["server_at"] as Int64?) },
                plan: try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT \(MessagesEngine.listTime("conversation.id")) FROM conversation").map { $0["detail"] as String }
            )
        }
        print("UPGRADE open \(openTook), times before \(before.times), after \(after.times), order \(after.order)")

        // Ran once each, in order, after the old ones.
        #expect(after.applied == before.applied + ["m15.list-time", "m16.unsent-list-time"])
        // Every chat: the time of its last real message by the rule; an empty one (no message, or
        // only the group's own lines) its own time.
        #expect(after.times == after.expected)
        for (id, t) in before.times where after.expected[id] == t.made {
            #expect(after.times[id] == t.made, "an empty chat keeps its time: \(id)")
        }
        // What that means for this phone, chat by chat (ids as the old build wrote them): Ben's
        // leads with Ana's message on its way, the restore-made empty chats (Eve's, the group with
        // only its lines) keep the restore as the time they were made, then Dan's, dated by Ana's
        // placeholder's server time, then Cat's. That placeholder is the newest row of its chat:
        // nothing on this phone proves the time is the unsend's (1 796 887 063 919) and not the
        // message's own (a message restored from a snapshot and unsent later looks the same),
        // so it stays, a minute later than the message (docs/decisions.md, residual error).
        #expect(after.times[1] == 1_796_890_754_047)
        #expect(after.times[5] == 1_796_890_694_035 && after.times[4] == 1_796_890_694_034)
        #expect(after.times[2] == 1_796_887_063_919)
        #expect(after.times[3] == 1_796_886_373_836)
        #expect(after.order == [1, 5, 4, 2, 3])
        // The list's order is the times' order.
        #expect(after.order == after.times.sorted { $0.value == $1.value ? $0.key > $1.key : $0.value > $1.value }.map(\.key))
        // No server time is proven wrong here, so none changes; every other row and column is as
        // it was.
        for row in before.serverTimes {
            let now = after.serverTimes.first { $0.id == row.id }?.at
            #expect(now == row.at, "message \(row.id)")
        }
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
