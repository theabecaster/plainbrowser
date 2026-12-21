import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Typing indicators (docs/decisions.md, "Messages: typing indicators"): when a signal goes, who
/// gets one, whose shows, and that nothing about it is ever stored, counted or retried.
/// Every test has a time limit: a wait that never ends fails here in a minute, not in a slot.
@Suite(.serialized, .timeLimit(.minutes(1))) struct TypingTests {
    private static let path = "/typing"

    /// Both sides know the account's Read Receipts choice (typing follows it).
    private func ready(_ devices: TestDevice...) async throws {
        for d in devices { try await eventually("the settings record is read") { await d.engine.readReceipts() } }
    }

    private func makePair(requests: Bool = false) async throws -> Pair {
        let pair = try await Pair.make(requests: requests)
        await pair.server.useClock(pair.clock)
        try await ready(pair.ana, pair.ben)
        // Ben can type only once the conversation has reached him; a signal before that is
        // refused, and the next one waits for the gap.
        if !requests {
            let c = pair.conversation
            try await eventually("the conversation reached Ben") { await pair.ben.probe.conversations.contains { $0.id == c } }
        }
        return pair
    }

    private func posts(_ pair: Pair) async -> Int { await pair.server.count(Self.path) }

    private func counts(_ d: TestDevice) async -> [String: Int64] {
        let store = await d.engine.store
        return (try? await store?.read { db in
            var out = [String: Int64]()
            for table in ["message", "replay", "receive_failure", "held_envelope", "outbox"] {
                out[table] = try db.int("SELECT count(*) FROM \(table)") ?? 0
            }
            out["unread"] = try db.int("SELECT coalesce(sum(unread_count), 0) FROM conversation") ?? 0
            out["queue"] = try db.int("SELECT queue_committed FROM account WHERE id = 1") ?? 0
            return out
        }) ?? [:]
    }

    /// The counts once nothing moves any more (profiles and receipts of the setup have landed).
    private func settled(_ d: TestDevice) async throws -> [String: Int64] {
        var last = await counts(d)
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(200))
            let now = await counts(d)
            if now == last { return now }
            last = now
        }
        return last
    }

    // MARK: The timing

    @Test func rulesStartRefreshAndStop() {
        let refresh = FixedChoices.messagesTypingRefresh, gap = FixedChoices.messagesTypingMinGap
        let timeout = FixedChoices.messagesTypingTimeout
        // The first keystroke sends; the ones after it send nothing until the refresh is due.
        #expect(TypingRules.next(wantsOn: true, sentOn: false, sinceSent: nil) == .send(true))
        #expect(TypingRules.next(wantsOn: true, sentOn: true, sinceSent: 0.1) == .nothing)
        #expect(TypingRules.next(wantsOn: true, sentOn: true, sinceSent: refresh - 0.1) == .nothing)
        #expect(TypingRules.next(wantsOn: true, sentOn: true, sinceSent: refresh) == .send(true))
        // "Stopped" goes at once outside the gap, waits for its end inside it, and is not sent
        // at all once the other side has dropped the bubble by itself.
        #expect(TypingRules.next(wantsOn: false, sentOn: true, sinceSent: gap) == .send(false))
        #expect(TypingRules.next(wantsOn: false, sentOn: true, sinceSent: 1) == .wait(gap - 1))
        #expect(TypingRules.next(wantsOn: false, sentOn: true, sinceSent: timeout) == .forget)
        #expect(TypingRules.next(wantsOn: false, sentOn: false, sinceSent: 1) == .nothing)
        #expect(TypingRules.next(wantsOn: false, sentOn: false, sinceSent: nil) == .nothing)
        // Typing again right after a "stopped" waits for the gap too.
        #expect(TypingRules.next(wantsOn: true, sentOn: false, sinceSent: 1) == .wait(gap - 1))
        // The numbers hold together: the server's 3 s limit, one lost refresh, never per keystroke.
        #expect(gap > 3)
        #expect(refresh >= gap)
        #expect(timeout >= 2 * refresh)
        #expect(timeout * 1000 < Double(MessagesRules.typingMaxAgeMs))
    }

    @Test func startRefreshAndStopReachTheOtherSide() async throws {
        let pair = try await makePair()
        let c = pair.conversation
        // Twenty keystrokes: one signal.
        for _ in 0..<20 { await pair.ana.engine.setTyping(true, conversationID: c) }
        try await eventually("Ben sees Ana typing") { await pair.ben.probe.typing[c] == ["ana"] }
        #expect(await posts(pair) == 1)
        // Still typing after the refresh time: one more, and Ben is told nothing new.
        pair.clock.advance(FixedChoices.messagesTypingRefresh + 0.2)
        for _ in 0..<5 { await pair.ana.engine.setTyping(true, conversationID: c) }
        try await eventually("the refresh") { await posts(pair) == 2 }
        #expect(await pair.ben.probe.typingEvents == ["ana"])
        // The refresh keeps the bubble past the first signal's end.
        pair.clock.advance(FixedChoices.messagesTypingTimeout - FixedChoices.messagesTypingRefresh)
        try await Task.sleep(for: .milliseconds(150))
        #expect(await pair.ben.probe.typing[c] == ["ana"])
        // The field cleared: "stopped", and the bubble leaves.
        await pair.ana.engine.setTyping(false, conversationID: c)
        try await eventually("Ben's bubble leaves") { await pair.ben.probe.typing[c] == nil }
        #expect(await posts(pair) == 3)
        #expect(await pair.server.typingRefused == 0)
        // Ana's own devices are never told: every envelope went to Ben.
        #expect(Set(await pair.server.typingTargets) == ["ben"])
        await pair.stop()
    }

    @Test func aBubbleWithoutARefreshTimesOut() async throws {
        let pair = try await makePair()
        let c = pair.conversation
        await pair.ana.engine.setTyping(true, conversationID: c)
        try await eventually("Ben sees Ana typing") { await pair.ben.probe.typing[c] == ["ana"] }
        pair.clock.advance(FixedChoices.messagesTypingTimeout - 1)
        try await Task.sleep(for: .milliseconds(150))
        #expect(await pair.ben.probe.typing[c] == ["ana"])
        pair.clock.advance(1.1)
        try await eventually("the bubble times out") { await pair.ben.probe.typing[c] == nil }
        #expect(await posts(pair) == 1)
        await pair.stop()
    }

    @Test func aStopInsideTheGapWaitsAndIsNeverRefused() async throws {
        let pair = try await makePair()
        let c = pair.conversation
        await pair.ana.engine.setTyping(true, conversationID: c)
        try await eventually("Ben sees Ana typing") { await pair.ben.probe.typing[c] == ["ana"] }
        // The field is cleared at once: the "stopped" waits for the server's limit.
        let stop = Task { await pair.ana.engine.setTyping(false, conversationID: c) }
        try await Task.sleep(for: .milliseconds(150))
        #expect(await posts(pair) == 1)
        #expect(await pair.ben.probe.typing[c] == ["ana"])
        pair.clock.advance(FixedChoices.messagesTypingMinGap)
        await stop.value
        try await eventually("Ben's bubble leaves") { await pair.ben.probe.typing[c] == nil }
        #expect(await posts(pair) == 2)
        #expect(await pair.server.typingRefused == 0)
        await pair.stop()
    }

    @Test func aMessageTakesTheBubblesPlaceWithNoStopSent() async throws {
        let pair = try await makePair()
        let c = pair.conversation
        await pair.ana.engine.setTyping(true, conversationID: c)
        try await eventually("Ben sees Ana typing") { await pair.ben.probe.typing[c] == ["ana"] }
        _ = await pair.ana.send("hi", in: c)
        try await eventually("the message") { await pair.ben.texts(in: c) == ["hi"] }
        try await eventually("the bubble leaves with it") { await pair.ben.probe.typing[c] == nil }
        pair.clock.advance(FixedChoices.messagesTypingMinGap)
        try await Task.sleep(for: .milliseconds(150))
        #expect(await posts(pair) == 1)
        // The next keystroke starts over.
        await pair.ana.engine.setTyping(true, conversationID: c)
        try await eventually("typing again") { await pair.ben.probe.typing[c] == ["ana"] }
        await pair.stop()
    }

    @Test func leavingTheConversationAndTheForegroundStop() async throws {
        let pair = try await makePair()
        let c = pair.conversation
        await pair.ana.engine.setTyping(true, conversationID: c)
        try await eventually("Ben sees Ana typing") { await pair.ben.probe.typing[c] == ["ana"] }
        pair.clock.advance(FixedChoices.messagesTypingMinGap)
        await pair.ana.engine.setActive(false)
        try await eventually("backgrounding sends stopped") { await pair.ben.probe.typing[c] == nil }
        #expect(await posts(pair) == 2)
        // And a stream that goes takes every bubble with it: a "stopped" would be missed.
        await pair.ana.engine.setActive(true)
        try await eventually("Ana is back") { await pair.ana.engine.connection == .connected }
        pair.clock.advance(FixedChoices.messagesTypingMinGap)
        await pair.ana.engine.setTyping(true, conversationID: c)
        try await eventually("Ben sees Ana typing again") { await pair.ben.probe.typing[c] == ["ana"] }
        await pair.ben.engine.setActive(false)
        try await eventually("no bubble without a stream") { await pair.ben.probe.typing[c] == nil }
        await pair.stop()
    }

    // MARK: A group

    @Test func aGroupShowsEachTyperInOrder() async throws {
        let server = FakeServer()
        let clock = TestClock()
        await server.useClock(clock)
        var people = [TestDevice]()
        for name in ["ana", "ben", "cy"] {
            let d = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", now: { clock.now })
            try await d.signUp(name: name, handle: name)
            await d.engine.setActive(true)
            people.append(d)
        }
        let ana = people[0], ben = people[1], cy = people[2]
        for d in people { try await eventually("stream") { await d.probe.connection == .connected } }
        try await ready(ana, ben, cy)
        let benID = await ben.accountID, cyID = await cy.accountID
        for id in [benID, cyID] { _ = try await ana.engine.openConversation(withAccount: id) }
        let group = try await ana.engine.createGroup(name: "Trip", memberAccountIDs: [benID, cyID])
        for d in [ben, cy] { try await eventually("the group", seconds: 30) { await d.probe.conversations.contains { $0.id == group } } }

        await ben.engine.setTyping(true, conversationID: group)
        try await eventually("Ana sees Ben") { await ana.probe.typing[group] == ["ben"] }
        try await eventually("Cy sees Ben") { await cy.probe.typing[group] == ["ben"] }
        clock.advance(1)
        await cy.engine.setTyping(true, conversationID: group)
        try await eventually("Ana sees both, Ben first") { await ana.probe.typing[group] == ["ben", "cy"] }
        // Each sees the others, never themselves.
        #expect(await ben.probe.typing[group] == ["cy"])
        #expect(await cy.probe.typing[group] == ["ben"])
        // Ben's message: his bubble goes, Cy's stays.
        _ = await ben.send("here", in: group)
        try await eventually("Ben's message") { await ana.said(in: group) == ["here"] }
        try await eventually("only Cy types") { await ana.probe.typing[group] == ["cy"] }
        clock.advance(FixedChoices.messagesTypingMinGap)
        await cy.engine.setTyping(false, conversationID: group)
        try await eventually("nobody types") { await ana.probe.typing[group] == nil }
        for d in people {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    // MARK: Who never gets one

    @Test func nothingToOrFromAPendingRequest() async throws {
        let pair = try await makePair(requests: true)
        let c = pair.conversation
        _ = await pair.ana.send("hi", in: c)
        try await eventually("Ben's request") { await pair.ben.probe.requests.contains { $0.id == c && $0.direction == .incoming } }
        // Neither side sends: Ana's request waits, Ben has not accepted.
        // Each call returns at once: nothing is waited for or tried again in a request.
        let asked = ContinuousClock.now
        for _ in 0..<5 {
            await pair.ana.engine.setTyping(true, conversationID: c)
            await pair.ben.engine.setTyping(true, conversationID: c)
        }
        #expect(ContinuousClock.now - asked < .seconds(1))
        try await Task.sleep(for: .milliseconds(200))
        #expect(await posts(pair) == 0)
        // A client that sends anyway (not this build): Ben, who has not accepted, shows nothing.
        let store = await pair.ana.engine.store
        _ = try await store?.write { db in try db.execute(sql: "UPDATE conversation SET outgoing_request = 0") }
        pair.clock.advance(FixedChoices.messagesTypingMinGap)
        await pair.ana.engine.setTyping(true, conversationID: c)
        try await eventually("the forced signal went") { await posts(pair) == 1 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await pair.ben.probe.typingEvents.isEmpty)
        // After the accept it works both ways.
        try await pair.ben.acceptRequest(c)
        try await eventually("accepted on both sides") {
            let a = await pair.ana.probe.conversations.first { $0.id == c }?.isWaitingForAccept == false
            let b = await pair.ben.probe.conversations.contains { $0.id == c }
            return a && b
        }
        pair.clock.advance(FixedChoices.messagesTypingRefresh + 0.1)
        await pair.ana.engine.setTyping(true, conversationID: c)
        try await eventually("Ben sees Ana typing") { await pair.ben.probe.typing[c] == ["ana"] }
        await pair.ben.engine.setTyping(true, conversationID: c)
        try await eventually("Ana sees Ben typing") { await pair.ana.probe.typing[c] == ["ben"] }
        await pair.stop()
    }

    @Test func nothingToOrFromABlockedPerson() async throws {
        let pair = try await makePair()
        let c = pair.conversation
        let benID = await pair.ben.accountID
        await pair.ben.engine.setTyping(true, conversationID: c)
        try await eventually("Ana sees Ben typing") { await pair.ana.probe.typing[c] == ["ben"] }
        // Blocking takes the bubble away at once.
        try await pair.ana.engine.setBlocked(true, accountID: benID)
        try await eventually("the bubble leaves with the block") { await pair.ana.probe.typing[c] == nil }
        // Ana sends nothing to Ben.
        await pair.ana.engine.setTyping(true, conversationID: c)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await pair.server.typingTargets == ["ana"])
        // Ben does not know and still sends; the server drops it, and even one a server relays
        // anyway is not shown.
        let before = await pair.ana.probe.typingEvents
        await pair.server.relayTypingBetweenBlocked(true)
        pair.clock.advance(FixedChoices.messagesTypingRefresh + 0.1)
        await pair.ben.engine.setTyping(true, conversationID: c)
        try await eventually("Ben's signal went") { await pair.server.typingTargets.count == 2 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await pair.ana.probe.typingEvents == before)
        await pair.stop()
    }

    @Test func readReceiptsOffNeitherSendsNorShows() async throws {
        let pair = try await makePair()
        let c = pair.conversation
        try await pair.ben.engine.setReadReceipts(false)
        await pair.ana.engine.setTyping(true, conversationID: c)
        try await eventually("Ana's signal went") { await posts(pair) == 1 }
        await pair.ben.engine.setTyping(true, conversationID: c)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await pair.ben.probe.typingEvents.isEmpty)
        #expect(await posts(pair) == 1)
        // Back on: both ways again.
        try await pair.ben.engine.setReadReceipts(true)
        pair.clock.advance(FixedChoices.messagesTypingRefresh + 0.1)
        await pair.ana.engine.setTyping(true, conversationID: c)
        try await eventually("Ben sees Ana typing") { await pair.ben.probe.typing[c] == ["ana"] }
        await pair.stop()
    }

    // MARK: Nothing kept

    /// A typing signal changes the bubble and nothing else: no message, no replay record, no
    /// unread count, no queue movement, nothing in the outbox. One the device cannot open, or one
    /// a server sends again, changes nothing at all, and the stream stays up. (A build from
    /// before typing drops the stream's `typing` event before opening it: `readStream`,
    /// `case .heartbeat, .typing, .unknown, .malformed: break`.)
    @Test func aSignalStoresNothingAndBadOnesAreIgnored() async throws {
        let pair = try await makePair()
        let c = pair.conversation
        let before = try await settled(pair.ben), mine = try await settled(pair.ana)
        let list = await pair.ben.probe.conversations
        await pair.ana.engine.setTyping(true, conversationID: c)
        try await eventually("Ben sees Ana typing") { await pair.ben.probe.typing[c] == ["ana"] }
        pair.clock.advance(FixedChoices.messagesTypingMinGap)
        await pair.ana.engine.setTyping(false, conversationID: c)
        try await eventually("Ben's bubble leaves") { await pair.ben.probe.typing[c] == nil }
        // The "typing" again, as a server that replays it would send: no bubble comes back.
        await pair.server.replayTyping(0)
        await pair.server.sendGarbageTyping(to: "ben", in: c, from: "ana")
        try await Task.sleep(for: .milliseconds(250))
        #expect(await pair.ben.probe.typingEvents == ["ana", ""])
        #expect(await counts(pair.ben) == before)
        #expect(await counts(pair.ana) == mine)
        #expect(await pair.ben.probe.conversations == list)
        #expect(await pair.ben.probe.connection == .connected)
        // The stream still carries messages.
        _ = await pair.ana.send("still here", in: c)
        try await eventually("a message after the signals") { await pair.ben.texts(in: c) == ["still here"] }
        await pair.stop()
    }
}
