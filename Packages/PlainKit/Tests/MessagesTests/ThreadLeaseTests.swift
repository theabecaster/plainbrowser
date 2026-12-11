import BrowserCore
import Foundation
import PlainSQLite
@testable import Messages
import MessagesCore
import Testing

/// The screens on one conversation share its window (`MessagesThread` leases; lead, 2026-12-11,
/// class C of chat-send-scroll: two windows cut each other's pages, an off-screen one asked for
/// the cut, a reconnect's window shared no row with the last). Each screen holds the oldest
/// message it shows; the window keeps it, and everything newer, through loads, cuts, closes,
/// messages coming in, and deletes, up to the cap.
@MainActor
@Suite(.serialized) struct ThreadLeaseTests {
    private struct Missing: Error {}

    /// `count` text messages from Ben, newer than any stored.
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
                        1_765_000_000_000 + seq * 60_000, StoredMessageKind.text.rawValue, StoredMessageState.received.rawValue, "Message \(seq)",
                    ]
                )
            }
        }
    }

    /// Reads until a read is the last one (a cut's own read may be on its way).
    private func settle(_ thread: MessagesThread) async {
        var settled = false
        for _ in 0..<6 where !settled { settled = await thread.refresh() }
        #expect(settled, "the window never settled")
    }

    /// A screen shows the window as it is: its oldest message is its anchor.
    private func show(_ thread: MessagesThread, _ lease: UUID) {
        let first = thread.messages.first.map { MessagesThread.LeaseAnchor(id: $0.id, sentAt: $0.sentAt) }
        thread.setLease(lease, oldest: first)
    }

    /// The same order of steps for a seed, on any machine.
    private struct Steps: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// The class rule, over random runs of three screens' steps with messages coming in and
    /// deleted between them: every open screen's anchor is in the window after every step; an
    /// anchor moves only when its message went, or more came in than the window may read; a
    /// closed screen's lease never comes back; the window never passes the cap.
    @Test(.timeLimit(.minutes(2)), arguments: 0..<8)
    func everyScreensOldestMessageStays(_ seed: Int) async throws {
        let pair = try await Pair.make()
        try await store(400, in: pair)
        let thread = MessagesThread(conversationID: pair.conversation, backend: pair.ana.engine)
        thread.capForTests = 300
        await settle(thread)
        var steps = Steps(state: UInt64(seed) &* 7919)
        let screens = [UUID(), UUID(), UUID()]
        var open = Set(screens)
        for screen in screens { show(thread, screen) }
        var log: [String] = []
        for _ in 0..<40 {
            let screen = screens[Int(steps.next() % 3)]
            let movedBefore = thread.anchorsMoved
            var mayMove = false
            switch steps.next() % 7 {
            case 0:
                log.append("load \(screen.uuidString.prefix(4))")
                await thread.loadEarlier()
                if open.contains(screen) { show(thread, screen) }
            case 1:
                log.append("drop \(screen.uuidString.prefix(4))")
                thread.dropEarlier(lease: screen)
                await settle(thread)
                if open.contains(screen) { show(thread, screen) }
            case 2:
                log.append("close \(screen.uuidString.prefix(4))")
                thread.endLease(screen)
                open.remove(screen)
                await settle(thread)
            case 3, 4:
                let count = Int(steps.next() % 40) + 1
                log.append("arrive \(count)")
                try await store(count, in: pair)
                await settle(thread)
            case 5:
                // A screen's oldest message is deleted.
                if let anchor = thread.leaseAnchorsForTests[screen], let anchor {
                    log.append("delete anchor of \(screen.uuidString.prefix(4))")
                    await pair.ana.engine.deleteLocally(messageID: anchor.id, conversationID: pair.conversation)
                    mayMove = true
                    await settle(thread)
                }
            default:
                log.append("show \(screen.uuidString.prefix(4))")
                if open.contains(screen) { show(thread, screen) }
            }
            let ids = Set(thread.messages.map(\.id))
            for screen in screens {
                let anchor = thread.leaseAnchorsForTests[screen]
                if !open.contains(screen) {
                    #expect(anchor == nil, "a closed screen's lease is back after \(log)")
                    continue
                }
                if let anchor, let anchor {
                    #expect(ids.contains(anchor.id), "a screen's oldest message left the window after \(log)")
                }
            }
            // At the cap, more came in than the window may hold: anchors give way, newer.
            if thread.messages.count < 280, !mayMove {
                #expect(thread.anchorsMoved == movedBefore, "an anchor moved with no reason after \(log)")
            }
            #expect(thread.messages.count <= 300, "the window passed the cap after \(log)")
        }
    }

    /// A screen's oldest message is deleted between reads: the next newer holds its place, in
    /// one read (no growing of the window to look for it).
    @Test(.timeLimit(.minutes(1))) func aDeletedAnchorGivesWayToTheNextNewer() async throws {
        let pair = try await Pair.make()
        try await store(200, in: pair)
        let thread = MessagesThread(conversationID: pair.conversation, backend: pair.ana.engine)
        await settle(thread)
        await thread.loadEarlier()
        let screen = UUID()
        show(thread, screen)
        let oldest = try #require(thread.messages.first), next = thread.messages[1]
        let count = thread.messages.count
        await pair.ana.engine.deleteLocally(messageID: oldest.id, conversationID: pair.conversation)
        await settle(thread)
        #expect((thread.leaseAnchorsForTests[screen] ?? nil) == MessagesThread.LeaseAnchor(id: next.id, sentAt: next.sentAt))
        #expect(thread.messages.count <= count, "the window grew looking for a deleted message")
    }

    /// At the cap, messages keep coming while a screen reads its oldest message: the oldest go,
    /// the screen's anchor moves to the oldest kept (it is told: `anchorsMoved`), and the window
    /// stays at the cap.
    @Test(.timeLimit(.minutes(1))) func atTheCapTheAnchorGivesWayNewer() async throws {
        let pair = try await Pair.make()
        try await store(300, in: pair)
        let thread = MessagesThread(conversationID: pair.conversation, backend: pair.ana.engine)
        thread.capForTests = 180
        await settle(thread)
        await thread.loadEarlier()
        await thread.loadEarlier()
        await thread.loadEarlier()
        #expect(thread.messages.count == 180)
        let screen = UUID()
        show(thread, screen)
        let before = thread.anchorsMoved
        try await store(30, in: pair)
        await settle(thread)
        #expect(thread.anchorsMoved == before + 1, "the screen was not told its anchor moved")
        let anchor = try #require(thread.leaseAnchorsForTests[screen] ?? nil)
        #expect(anchor.id == thread.messages.first?.id, "the anchor is not the oldest kept")
        #expect(thread.messages.count <= 180)
    }

    /// A closed screen's pages go when no other screen shows them, its lease is ended for good
    /// (a late word from it makes none), and closing twice changes nothing.
    @Test(.timeLimit(.minutes(1))) func aClosedScreensPagesGo() async throws {
        let pair = try await Pair.make()
        try await store(300, in: pair)
        let page = MessagesThread.pageSize
        let thread = MessagesThread(conversationID: pair.conversation, backend: pair.ana.engine)
        await settle(thread)
        let reading = UUID(), newest = UUID()
        await thread.loadEarlier()
        await thread.loadEarlier()
        show(thread, reading)
        // The other screen at its newest message: the reading screen's pages stay.
        thread.dropEarlier(lease: newest)
        await settle(thread)
        #expect(thread.messages.count == page * 3, "a screen at the newest message cut the pages another shows")
        thread.endLease(reading)
        thread.endLease(reading)
        await settle(thread)
        #expect(thread.messages.count == page, "the closed screen's pages stayed")
        show(thread, reading)
        #expect(thread.leaseAnchorsForTests[reading] == nil, "a closed screen made a lease again")
    }
}
