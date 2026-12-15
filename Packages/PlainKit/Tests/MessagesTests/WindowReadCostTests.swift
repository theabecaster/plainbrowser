import BrowserCore
import Foundation
import PlainSQLite
@testable import Messages
import MessagesCore
import Testing

/// What reading a conversation's window costs as it grows (chat-send-scroll lane): the store
/// re-reads the whole window for every change (`MessagesThread.load`), and an earlier page grows
/// it by 60. A conversation of 3,000 stored messages read at 60, 600 and 3,000, the median of five
/// in milliseconds, printed as `COST` lines. Also the thread's compare of two equal windows, the
/// main thread's share of a read. Debug builds: the numbers compare runs.
@Suite(.serialized) struct WindowReadCostTests {
    private struct Missing: Error {}

    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    private static func report(_ name: String, _ count: Int, _ values: [Double]) {
        let sorted = values.sorted()
        print("COST \(name) n=\(count) ms=\(String(format: "%.2f", sorted[sorted.count / 2]))")
    }

    @Test func readingTheWindowAt60_600And3000() async throws {
        let pair = try await Pair.make()
        let store = try #require(await pair.ana.engine.store)
        let conversation = pair.conversation
        let total = 3000
        try await store.write { db in
            guard let row = try Int64.fetchOne(db, sql: "SELECT id FROM conversation WHERE server_id = ?", arguments: [conversation]) else {
                throw Missing()
            }
            let authors = try Int64.fetchAll(db, sql: "SELECT id FROM contact ORDER BY id")
            guard !authors.isEmpty else { throw Missing() }
            let first = (try Int64.fetchOne(db, sql: "SELECT max(sort_key) FROM message WHERE conversation_id = ?", arguments: [row]) ?? 0) + 1
            let lines = ["On my way", "Did anyone check the weather for Sunday?", "Yes", "That makes sense. I think the second loop is better, because it keeps us off the main road."]
            for index in 0..<total {
                let seq = first + Int64(index)
                let client = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
                try db.execute(
                    sql: """
                        INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state, body)
                        VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        row, authors[index % authors.count], client, seq, seq, 1_765_000_000_000 + seq * 60_000, 1_765_000_000_000 + seq * 60_000,
                        StoredMessageKind.text.rawValue, StoredMessageState.received.rawValue, lines[index % lines.count],
                    ]
                )
            }
        }
        for count in [60, 600, total] {
            var read: [Double] = [], compare: [Double] = []
            for _ in 0..<5 {
                let start = ContinuousClock.now
                let page = await pair.ana.engine.messages(conversationID: conversation, limit: count)
                read.append(Self.milliseconds(ContinuousClock.now - start))
                #expect(page.items.count >= count)
                // Two reads' windows, equal and apart in memory, as the thread compares them.
                let again = await pair.ana.engine.messages(conversationID: conversation, limit: count).items
                let compared = ContinuousClock.now
                let same = page.items == again
                compare.append(Self.milliseconds(ContinuousClock.now - compared))
                #expect(same)
            }
            Self.report("engine.read", count, read)
            Self.report("thread.compare", count, compare)
        }
    }
}
