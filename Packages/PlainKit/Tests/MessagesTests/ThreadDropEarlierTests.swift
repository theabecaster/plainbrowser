import BrowserCore
import Foundation
import PlainSQLite
@testable import Messages
import MessagesCore
import Testing

/// Back at the newest message, a conversation lets go of the earlier pages it read on the way up
/// (`MessagesThread.dropEarlier`, chat-send-scroll lane): at once, so no read answering later can
/// take away rows the person has scrolled back into.
@MainActor
@Suite(.serialized) struct ThreadDropEarlierTests {
    private struct Missing: Error {}

    /// `count` text messages from Ben in the pair's conversation, oldest first.
    private func store(_ count: Int, in pair: Pair) async throws {
        let store = try #require(await pair.ana.engine.store)
        let conversation = pair.conversation
        try await store.write { db in
            guard let row = try Int64.fetchOne(db, sql: "SELECT id FROM conversation WHERE server_id = ?", arguments: [conversation]),
                  let author = try Int64.fetchOne(db, sql: "SELECT id FROM contact ORDER BY id DESC LIMIT 1") else { throw Missing() }
            let first = (try Int64.fetchOne(db, sql: "SELECT max(sort_key) FROM message WHERE conversation_id = ?", arguments: [row]) ?? 0) + 1
            for index in 0..<count {
                let seq = first + Int64(index)
                try db.execute(
                    sql: """
                        INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state, body)
                        VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        row, author, Data((0..<16).map { _ in UInt8.random(in: 0...255) }), seq, seq, 1_765_000_000_000 + seq * 60_000,
                        1_765_000_000_000 + seq * 60_000, StoredMessageKind.text.rawValue, StoredMessageState.received.rawValue, "Message \(index)",
                    ]
                )
            }
        }
    }

    /// `count` photo changes in a row from Ben: one line for the run (the engine coalesces them).
    private func storePhotoChanges(_ count: Int, in pair: Pair) async throws {
        let store = try #require(await pair.ana.engine.store)
        let conversation = pair.conversation
        try await store.write { db in
            guard let row = try Int64.fetchOne(db, sql: "SELECT id FROM conversation WHERE server_id = ?", arguments: [conversation]),
                  let author = try Int64.fetchOne(db, sql: "SELECT id FROM contact ORDER BY id DESC LIMIT 1") else { throw Missing() }
            let first = (try Int64.fetchOne(db, sql: "SELECT max(sort_key) FROM message WHERE conversation_id = ?", arguments: [row]) ?? 0) + 1
            for index in 0..<count {
                let seq = first + Int64(index)
                let notice = try JSONEncoder().encode(StoredNotice(photo: String(repeating: "\(index % 10)", count: 64)))
                try db.execute(
                    sql: """
                        INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state, card_data)
                        VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        row, author, Data((0..<16).map { _ in UInt8.random(in: 0...255) }), seq, seq, 1_765_000_000_000 + seq * 60_000,
                        1_765_000_000_000 + seq * 60_000, StoredMessageKind.system.rawValue, StoredMessageState.received.rawValue, notice,
                    ]
                )
            }
        }
    }

    /// A run of photo changes in the newest page is one line for several stored rows: the cut keeps
    /// what one page holds, so the read that follows takes nothing the cut kept (Codex review,
    /// round 3: the cut counted lines, and the read took the extra messages away later, maybe from
    /// under the person's eye).
    @Test func theCutKeepsWhatTheNextReadHolds() async throws {
        let pair = try await Pair.make()
        try await store(200, in: pair)
        try await storePhotoChanges(4, in: pair)
        try await store(30, in: pair)
        let thread = MessagesThread(conversationID: pair.conversation, backend: pair.ana.engine)
        #expect(await thread.refresh())
        await thread.loadEarlier()
        await thread.loadEarlier()
        thread.dropEarlier()
        let cut = thread.messages.map(\.id)
        // The drop's own read is on its way and wins over one started before it answers: read
        // until a read is the last one.
        var settled = false
        for _ in 0..<5 where !settled { settled = await thread.refresh() }
        #expect(settled)
        let read = thread.messages.map(\.id)
        #expect(Array(read.suffix(cut.count)) == cut, "the read holds every row the cut kept (cut \(cut.count), read \(read.count))")
        #expect(read.count == MessagesThread.pageSize - 3, "one page: 60 stored rows, four photo changes as one line")
    }

    /// What the screen makes of the window is made off the main actor with each read, from the
    /// last read's, and holds the window's own array: the adapter finds it in a step, so a message
    /// that comes in into a long window costs the main actor what it changed (chat-send-scroll
    /// lane, lead 2026-12-10).
    @Test func eachReadDerivesOffTheMainActorFromTheLastOne() async throws {
        let pair = try await Pair.make()
        try await store(120, in: pair)
        let thread = MessagesThread(conversationID: pair.conversation, backend: pair.ana.engine)
        final class Calls: @unchecked Sendable {
            let lock = NSLock()
            var onMain: [Bool] = []
            var hadLast: [Bool] = []
        }
        let calls = Calls()
        thread.derive = { items, last in
            calls.lock.withLock {
                calls.onMain.append(Thread.isMainThread)
                calls.hadLast.append(last != nil)
            }
            return items.count
        }
        #expect(await thread.refresh())
        let first = try #require(thread.derived)
        #expect(first.items == thread.messages && first.output as? Int == thread.messages.count)
        try await store(1, in: pair)
        #expect(await thread.refresh())
        let second = try #require(thread.derived)
        #expect(second.items == thread.messages && second.output as? Int == thread.messages.count)
        // Nothing changed: no new work.
        #expect(await thread.refresh())
        calls.lock.withLock {
            #expect(calls.onMain == [false, false], "made on the main actor: \(calls.onMain)")
            #expect(calls.hadLast == [false, true], "the second read starts from the first's")
        }
    }

    @Test func theEarlierPagesGoAtOnceAndStayGone() async throws {
        let pair = try await Pair.make()
        try await store(300, in: pair)
        let page = MessagesThread.pageSize
        let thread = MessagesThread(conversationID: pair.conversation, backend: pair.ana.engine)
        #expect(await thread.refresh())
        await thread.loadEarlier()
        await thread.loadEarlier()
        #expect(thread.messages.count == page * 3)
        let newest = thread.messages.suffix(page).map(\.id)

        thread.dropEarlier()
        // Now, before any read answers.
        #expect(thread.messages.map(\.id) == newest, "the newest page, at once")
        #expect(thread.hasEarlier)

        // The next read is of one page: the earlier ones stay gone.
        _ = await thread.refresh()
        #expect(thread.messages.map(\.id) == newest)
        await thread.loadEarlier()
        #expect(thread.messages.count == page * 2, "the pages come back one at a time")
    }

    /// Up again before the drop's own read answers: the earlier page asked for wins, and the rows
    /// at the top stay (Codex review: a late read must not take rows the person scrolled into).
    @Test func anEarlierPageAskedForRightAfterTheDropWins() async throws {
        let pair = try await Pair.make()
        try await store(300, in: pair)
        let page = MessagesThread.pageSize
        let thread = MessagesThread(conversationID: pair.conversation, backend: pair.ana.engine)
        #expect(await thread.refresh())
        await thread.loadEarlier()
        await thread.loadEarlier()
        let twoPages = thread.messages.suffix(page * 2).map(\.id)

        thread.dropEarlier()
        await thread.loadEarlier()
        // The drop's read, scheduled first, may answer after: give it every chance.
        for _ in 0..<20 { await Task.yield() }
        _ = await thread.refresh()
        #expect(thread.messages.map(\.id) == twoPages, "two pages, the newest first page and the one asked for")
    }
}
