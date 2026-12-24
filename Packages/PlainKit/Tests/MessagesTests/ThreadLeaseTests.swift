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

    /// The senders' clocks: in the store's order, the same, or running backwards (a sender's
    /// clock decides `sentAt`; the store orders by its own key).
    enum Clock: String, CaseIterable, Sendable { case rising, same, backwards }

    /// `count` text messages from Ben, after any stored.
    private func store(_ count: Int, in pair: Pair, clock: Clock = .rising) async throws {
        let store = try #require(await pair.ana.engine.store)
        let conversation = pair.conversation
        try await store.write { db in
            guard let row = try Int64.fetchOne(db, sql: "SELECT id FROM conversation WHERE server_id = ?", arguments: [conversation]),
                  let author = try Int64.fetchOne(db, sql: "SELECT id FROM contact ORDER BY id DESC LIMIT 1") else { throw Missing() }
            let first = (try Int64.fetchOne(db, sql: "SELECT max(sort_key) FROM message WHERE conversation_id = ?", arguments: [row]) ?? 0) + 1
            for index in 0..<count {
                let seq = first + Int64(index)
                let sent: Int64 = switch clock {
                case .rising: 1_765_000_000_000 + seq * 60_000
                case .same: 1_765_000_000_000
                case .backwards: 1_765_000_000_000 - seq * 60_000
                }
                try db.execute(
                    sql: """
                        INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state, body)
                        VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        row, author, Data((0..<16).map { _ in UInt8.random(in: 0...255) }), seq, seq, sent,
                        sent, StoredMessageKind.text.rawValue, StoredMessageState.received.rawValue, "Message \(seq)",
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

    /// A screen shows the window as it is: its first message is its anchor; `held`, a menu holds
    /// rows back from a few messages on as well.
    private func show(_ thread: MessagesThread, _ lease: UUID, held: Bool = false) {
        var anchors = thread.messages.first.map { [$0.id] } ?? []
        if held, thread.messages.count > 5 { anchors.append(thread.messages[5].id) }
        thread.setLease(lease, anchors: anchors)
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
    /// The senders' clocks run any way (Codex review on 72a3e659d: a date decided which message
    /// was older, and a tie read a slid-out anchor as deleted).
    @Test(.timeLimit(.minutes(2)), arguments: Clock.allCases, 0..<4)
    func everyScreensOldestMessageStays(_ clock: Clock, _ seed: Int) async throws {
        let pair = try await Pair.make()
        try await store(400, in: pair, clock: clock)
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
                try await store(count, in: pair, clock: clock)
                await settle(thread)
            case 5:
                // A screen's oldest message is deleted.
                if let anchor = thread.leaseAnchorsForTests[screen]?.first {
                    log.append("delete anchor of \(screen.uuidString.prefix(4))")
                    await pair.ana.engine.deleteLocally(messageID: anchor, conversationID: pair.conversation)
                    mayMove = true
                    await settle(thread)
                }
            default:
                let held = steps.next() % 2 == 0
                log.append("show \(screen.uuidString.prefix(4))\(held ? " with a menu" : "")")
                if open.contains(screen) { show(thread, screen, held: held) }
            }
            let ids = Set(thread.messages.map(\.id))
            for screen in screens {
                let anchors = thread.leaseAnchorsForTests[screen]
                if !open.contains(screen) {
                    #expect(anchors == nil, "a closed screen's lease is back after \(log)")
                    continue
                }
                for anchor in anchors ?? [] {
                    #expect(ids.contains(anchor), "a screen's oldest message left the window after \(log)")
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
        #expect(thread.leaseAnchorsForTests[screen] == [next.id])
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
        let anchor = try #require(thread.leaseAnchorsForTests[screen]?.first)
        #expect(anchor == thread.messages.first?.id, "the anchor is not the oldest kept")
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

    /// A screen holds the window by a message two pages up, its senders' clocks running
    /// backwards: another screen's cut keeps it, and everything newer (Codex review on
    /// 72a3e659d: the cut compared dates, and let this page go).
    @Test(.timeLimit(.minutes(1))) func aScreensAnchorAnywhereHoldsTheCut() async throws {
        let pair = try await Pair.make()
        try await store(300, in: pair, clock: .backwards)
        let thread = MessagesThread(conversationID: pair.conversation, backend: pair.ana.engine)
        await settle(thread)
        await thread.loadEarlier()
        await thread.loadEarlier()
        let reading = UUID(), other = UUID()
        let anchor = thread.messages[70].id
        thread.setLease(reading, anchors: [anchor])
        thread.dropEarlier(lease: other)
        await settle(thread)
        #expect(thread.messages.contains { $0.id == anchor }, "another screen's cut took the rows a screen shows")
    }

    /// A screen moves its own anchor while a read's check of the old one is on its way: the
    /// check's answer never takes the screen's word back (Codex review on 72a3e659d).
    @Test(.timeLimit(.minutes(1))) func aCheckNeverOverwritesANewerLease() async throws {
        let pair = try await Pair.make()
        try await store(200, in: pair)
        let thread = MessagesThread(conversationID: pair.conversation, backend: pair.ana.engine)
        await settle(thread)
        await thread.loadEarlier()
        let screen = UUID()
        let gone = thread.messages[5].id, older = thread.messages[0].id
        thread.setLease(screen, anchors: [gone])
        await pair.ana.engine.deleteLocally(messageID: gone, conversationID: pair.conversation)
        thread.anchorsCheckedForTests = {
            // The screen showed older rows meanwhile.
            thread.setLease(screen, anchors: [older])
            thread.anchorsCheckedForTests = nil
        }
        await settle(thread)
        #expect(thread.leaseAnchorsForTests[screen] == [older], "the check put back an anchor the screen had moved")
        #expect(thread.messages.contains { $0.id == older })
    }

    /// Two screens show one conversation at its newest page; screen A asks for an earlier page,
    /// and before A measures those rows and updates its lease, screen B (still at the newest)
    /// asks for a cut: the page A just loaded must stay in the thread's messages (Codex r1 on
    /// 41623e1c7: A's lease still named its previous first message inside the newest page, so
    /// `cutToLeases` dropped the page A had just loaded).
    @Test(.timeLimit(.minutes(1))) func aCutBeforeTheRequesterSetsItsNewLeaseKeepsTheLoadedPage() async throws {
        let pair = try await Pair.make()
        try await store(200, in: pair)
        let page = MessagesThread.pageSize
        let thread = MessagesThread(conversationID: pair.conversation, backend: pair.ana.engine)
        await settle(thread)
        try #require(thread.messages.count == page)
        let screenA = UUID(), screenB = UUID()
        show(thread, screenA)
        show(thread, screenB)
        // Screen A asks for an earlier page, bringing the window to two pages.
        await thread.loadEarlier()
        try #require(thread.messages.count == page * 2)
        let loadedOldest = try #require(thread.messages.first?.id)
        // Before screen A sets its new lease, screen B (at the newest) asks for a cut.
        thread.dropEarlier(lease: screenB)
        await settle(thread)
        #expect(thread.messages.count >= page * 2, "a cut before the requester updated its lease dropped the page it just loaded")
        #expect(thread.messages.contains { $0.id == loadedOldest }, "the oldest message of the page A loaded was lost to B's cut")
    }
}
