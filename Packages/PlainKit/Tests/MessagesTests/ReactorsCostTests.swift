import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// What the reactions' card waits for (reaction-who): the read of one message's people, in a chat
/// of normal size (60 messages) and in a long one (3000). It finds the message by its index, so a
/// longer history costs nothing more.
@Suite(.serialized) struct ReactorsCostTests {
    private struct Missing: Error {}

    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    @Test func readingWhoReactedAt60And3000() async throws {
        let pair = try await Pair.make()
        let store = try #require(await pair.ana.engine.store)
        let conversation = pair.conversation
        var added = 0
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
                    // Every tenth message has reactions, one from each person.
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
            var times: [Double] = []
            for _ in 0..<7 {
                let start = ContinuousClock.now
                let found = await pair.ana.engine.reactors(conversationID: conversation, messageID: id, author: author)
                times.append(Self.milliseconds(ContinuousClock.now - start))
                #expect(!found.isEmpty)
            }
            let sorted = times.sorted()
            print("COST reactors.read n=\(total) ms=\(String(format: "%.2f", sorted[sorted.count / 2]))")
            // A card waits for this read: far under a frame's worth on any Mac.
            #expect(sorted[sorted.count / 2] < 16)
        }
        await pair.stop()
    }
}
