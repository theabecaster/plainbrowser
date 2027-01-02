import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import SQLite3
import Synchronization
import Testing

/// The read of one message's people, in a chat of normal size (60 messages) and a long one (3000).
/// It finds the message by its index, so a longer history costs nothing more.
@Suite(.serialized) struct ReactorsCostTests {
    private struct Missing: Error {}

    /// SQLite's steps on one connection for what names the reactions or the message: the work, the same on a busy Mac.
    private final class Steps: Sendable {
        private let state = Mutex((message: "", count: 0))

        /// Kept alive until `stop`: SQLite holds no reference of its own.
        func start(_ store: SessionStore) async throws {
            try await store.read { db in
                _ = sqlite3_trace_v2(db.sqliteConnection, UInt32(SQLITE_TRACE_PROFILE), { _, context, statement, _ in
                    guard let context, let statement else { return 0 }
                    Unmanaged<Steps>.fromOpaque(context).takeUnretainedValue().ended(OpaquePointer(statement))
                    return 0
                }, Unmanaged.passRetained(self).toOpaque())
            }
        }

        func stop(_ store: SessionStore) async throws {
            try await store.read { db in
                _ = sqlite3_trace_v2(db.sqliteConnection, 0, nil, nil)
                Unmanaged.passUnretained(self).release()
            }
        }

        private func ended(_ statement: OpaquePointer) {
            let steps = Int(sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_VM_STEP, 1))
            guard let sql = sqlite3_expanded_sql(statement) else { return }
            defer { sqlite3_free(sql) }
            let words = String(cString: sql).lowercased()
            state.withLock { if words.contains("reaction") || words.contains($0.message) { $0.count += steps } }
        }

        func count(for message: Data, _ work: () async -> Void) async -> Int {
            let hex = message.map { String(format: "%02x", $0) }.joined()
            state.withLock { $0 = (hex, 0) }
            await work()
            return state.withLock { $0.count }
        }
    }

    @Test func readingWhoReactedAt60And3000() async throws {
        let pair = try await Pair.make()
        let store = try #require(await pair.ana.engine.store)
        let reads = try await store.read { Int(bitPattern: $0.sqliteConnection) }, writes = try await store.write { Int(bitPattern: $0.sqliteConnection) }
        #expect(reads == writes, "one connection, so the trace sees every read")
        let conversation = pair.conversation
        var added = 0
        var work: [Int] = []
        let steps = Steps()
        try await steps.start(store)
        for total in [60, 3000] {
            let already = added
            let (client, author) = try await store.write { db -> (Data, String) in
                guard let row = try Int64.fetchOne(db, sql: "SELECT id FROM conversation WHERE server_id = ?", arguments: [conversation]) else {
                    throw Missing()
                }
                let authors = try Int64.fetchAll(db, sql: "SELECT id FROM contact ORDER BY id")
                guard !authors.isEmpty else { throw Missing() }
                let first = (try Int64.fetchOne(db, sql: "SELECT max(sort_key) FROM message WHERE conversation_id = ?", arguments: [row]) ?? 0) + 1
                var last = (Data(), "")
                for index in 0..<(total - already) {
                    let seq = first + Int64(index)
                    let client = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
                    let author = authors[index % authors.count]
                    try db.execute(
                        sql: """
                            INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state, body)
                            VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?)
                            """,
                        arguments: [
                            row, author, client, seq, seq, 1_765_000_000_000 + seq * 60_000, 1_765_000_000_000 + seq * 60_000,
                            StoredMessageKind.text.rawValue, StoredMessageState.received.rawValue, "Saturday at the trailhead?",
                        ]
                    )
                    if index % 10 == 0 {
                        let message = db.lastInsertedRowID
                        for (n, reactor) in authors.enumerated() {
                            try db.execute(
                                sql: "INSERT INTO reaction (message_id, reactor_id, emoji, client_id, seq, sent_at) VALUES (?, ?, ?, ?, ?, ?)",
                                arguments: [message, reactor, ["👍", "❤️", "😂"][n % 3], Data((0..<16).map { _ in UInt8.random(in: 0...255) }), seq, 1_765_000_000_000 + seq * 60_000 + Int64(n)]
                            )
                        }
                        last = (client, try String.fetchOne(db, sql: "SELECT account_id FROM contact WHERE id = ?", arguments: [author]) ?? "")
                    }
                }
                return last
            }
            added = total
            let id = try #require(ID16(blob: client)).uuidString
            for _ in 0..<7 {
                work.append(await steps.count(for: client) {
                    #expect(await !pair.ana.engine.reactors(conversationID: conversation, messageID: id, author: author).isEmpty)
                })
            }
        }
        try await steps.stop(store)
        print("COST reactors.read steps=\(work)")
        // The first read of each size counts like the others: no scan hides behind a cache.
        #expect(work[0] > 0)
        #expect(Set(work).count == 1)
        await pair.stop()
    }
}
