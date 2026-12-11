import Foundation
@testable import MessagesCore
import Testing

/// Milestone 3: storage §6's own-action rules R1 to R4 and invariants I1 to I5 as a state machine.
@Suite struct LedgerTests {
    typealias L = ConversationLedger
    let me = id(1), myDevice = id(0x11), myOther = id(0x12), ben = id(2), benDevice = id(0x21)
    let now: UInt64 = 1_796_342_400_000

    private func ledger() -> L { L(ownAccount: me, ownDevice: myDevice) }
    private func cid(_ n: UInt16, at: UInt64? = nil) -> ID16 { Identifiers.clientID(timestampMs: at ?? now, randomA: n, randomB: UInt64(n)) }
    private func text(_ s: String) -> Body { .text(text: s, mentions: []) }
    private func mine(_ client: ID16, seq: UInt64, _ body: Body, device: ID16? = nil, at: UInt64? = nil) -> L.Incoming {
        .init(sender: me, senderDevice: device ?? myDevice, clientID: client, seq: seq, sentAt: at ?? now, body: body)
    }
    private func bens(_ client: ID16, seq: UInt64, _ body: Body, at: UInt64? = nil) -> L.Incoming {
        .init(sender: ben, senderDevice: benDevice, clientID: client, seq: seq, sentAt: at ?? now, body: body)
    }
    private func key(_ author: ID16, _ client: ID16) -> L.MessageKey { .init(author: author, clientID: client) }

    /// State test: "a device's own `self` copy delivered twice under two `seq` values, for a
    /// message, an edit and a reaction (one effect)" (protocol §15).
    @Test func ownSelfCopyTwiceUnderTwoSeqsHasOneEffect() {
        var l = ledger()
        let m = cid(1), e = cid(2), r = cid(3)
        l.send(clientID: m, body: text("hi"), sentAt: now)
        #expect(l.replay.isEmpty)  // a send writes no key
        #expect({ l.ingest(mine(m, seq: 10, text("hi"))) == .applied }())
        #expect(l.messages[key(me, m)]?.seq == 10 && l.messages[key(me, m)]?.state == .sent && l.outbox[m] == nil)
        #expect({ l.ingest(mine(m, seq: 99, text("hi"))) == .duplicate }())
        #expect(l.messages[key(me, m)]?.seq == 10 && l.messages.count == 1)

        // An own edit writes only its outbox item; the copy applies it, once.
        l.sendEffect(clientID: e, kind: .edit, target: key(me, m))
        #expect(l.messages[key(me, m)]?.content == text("hi"))
        l.answer(e, .accepted(seq: 11))
        #expect(l.outbox[e]?.state == .accepted && l.messages[key(me, m)]?.content == text("hi"))
        #expect({ l.ingest(mine(e, seq: 11, .editText(target: m, text: "hey"))) == .applied }())
        #expect({ l.ingest(mine(e, seq: 12, .editText(target: m, text: "hey"))) == .duplicate }())
        #expect(l.messages[key(me, m)]?.content == text("hey") && l.messages[key(me, m)]?.editCount == 1 && l.outbox[e] == nil)

        l.sendEffect(clientID: r, kind: .reaction, target: key(me, m))
        #expect({ l.ingest(mine(r, seq: 13, .reaction(target: m, targetAuthor: me, emoji: "👍", remove: false))) == .applied }())
        #expect({ l.ingest(mine(r, seq: 14, .reaction(target: m, targetAuthor: me, emoji: "👍", remove: false))) == .duplicate }())
        #expect(l.messages[key(me, m)]?.reactions[me] == L.Reaction(emoji: "👍", seq: 13))
    }

    @Test func answerAndCopyInEitherOrder() {
        // The answer first: the copy has nothing left to change.
        var a = ledger()
        let m = cid(1)
        a.send(clientID: m, body: text("x"), sentAt: now)
        a.markSealed(m)
        a.answer(m, .accepted(seq: 7))
        #expect(a.messages[key(me, m)]?.seq == 7 && a.outbox[m] == nil)
        #expect({ a.ingest(mine(m, seq: 7, text("x"))) == .applied }())
        // The copy first: the answer finds no outbox row and changes nothing (R3).
        var b = ledger()
        b.send(clientID: m, body: text("x"), sentAt: now)
        #expect({ b.ingest(mine(m, seq: 7, text("x"))) == .applied }())
        let before = b
        b.answer(m, .accepted(seq: 8))
        b.answer(m, .refused)
        #expect(b == before)
        #expect(a.messages == b.messages)
        // A copy from another device of the account, with no row here: inserted as an own message.
        var c = ledger()
        #expect({ c.ingest(mine(m, seq: 7, text("x"), device: myOther)) == .applied }())
        #expect(c.messages[key(me, m)]?.state == .sent)
    }

    /// State test: "a copy of a deleted message delivered late (no effect)" (protocol §15).
    @Test func deletedStaysDeleted() {
        var l = ledger()
        let m = cid(1), other = cid(2), pending = cid(3)
        l.send(clientID: m, body: text("mine"), sentAt: now)
        l.markSealed(m)
        #expect({ l.ingest(bens(other, seq: 4, text("ben's"))) == .applied }())
        l.send(clientID: pending, body: text("in flight"), sentAt: now)
        #expect({ l.deleteConversation() == 4 }())
        #expect(l.messages.isEmpty && l.outbox.isEmpty && l.clearedSeq == 4)
        // The own message's copy, late and above the cutoff: its key was written at deletion (R4).
        #expect({ l.ingest(mine(m, seq: 9, text("mine"))) == .duplicate }())
        #expect({ l.ingest(mine(pending, seq: 10, text("in flight"))) == .duplicate }())
        // An answer after deletion finds no row.
        l.answer(m, .accepted(seq: 9))
        // Ben's message replayed under a new seq: consumed. A message this device never stored,
        // at or below the cutoff: the key only (the gate). Above it: new (limit L2).
        #expect({ l.ingest(bens(other, seq: 11, text("ben's"))) == .duplicate }())
        #expect({ l.ingest(bens(cid(4), seq: 3, text("old"))) == .gated }())
        #expect({ l.ingest(bens(cid(4), seq: 12, text("old"))) == .duplicate }())
        #expect(l.messages.isEmpty)
        #expect({ l.ingest(bens(cid(5), seq: 13, text("new"))) == .applied && l.messages.count == 1 }())

        // An answer at or below `cleared_seq` deletes the message and writes its key.
        var g = ledger()
        _ = g.ingest(mine(.zero, seq: 20, .sync(.deleteConversation(conversation: id(9), throughSeq: 20)), device: myOther))
        g.send(clientID: m, body: text("x"), sentAt: now)
        g.answer(m, .accepted(seq: 15))
        #expect({ g.messages.isEmpty && g.ingest(mine(m, seq: 15, text("x"))) == .duplicate }())
        // A `sync` from another device keeps messages above its cutoff or without a seq.
        var s = ledger()
        _ = s.ingest(bens(cid(6), seq: 5, text("a")))
        _ = s.ingest(bens(cid(7), seq: 8, text("b")))
        s.send(clientID: cid(8), body: text("queued"), sentAt: now)
        _ = s.ingest(mine(cid(9), seq: 9, .sync(.deleteConversation(conversation: id(9), throughSeq: 6)), device: myOther))
        #expect(Set(s.messages.keys) == [key(ben, cid(7)), key(me, cid(8))] && s.clearedSeq == 6 && s.outbox[cid(8)] != nil)
        // Ben cannot delete my conversation with a `sync`.
        #expect({ s.ingest(bens(cid(10), seq: 10, .sync(.deleteConversation(conversation: id(9), throughSeq: 99)))) == .dropped }())
    }

    @Test func unsentStaysUnsent() {
        var l = ledger()
        let m = cid(1), u = cid(2), e = cid(3)
        _ = l.ingest(bens(m, seq: 1, text("oops")))
        _ = l.ingest(bens(cid(9), seq: 2, .reaction(target: m, targetAuthor: ben, emoji: "👍", remove: false)))
        // Only the author unsends; only within 24 h as a recipient: a sender offers 2 minutes
        // (2026-12-07), and an unsend from a build that still offered 24 hours keeps landing.
        #expect({ l.ingest(mine(cid(8), seq: 3, .unsend(target: m, targetSeq: 1, previous: nil))) == .parked }())
        #expect({ l.ingest(bens(cid(7), seq: 4, .unsend(target: m, targetSeq: 1, previous: nil), at: now + 86_400_001)) == .dropped }())
        #expect(MessagesRules.unsendWindowMs == 120_000 && MessagesRules.unsendAcceptWindowMs == 86_400_000)
        #expect({ l.ingest(bens(u, seq: 5, .unsend(target: m, targetSeq: 1, previous: nil))) == .applied }())
        let row = l.messages[key(ben, m)]
        #expect(row?.state == .unsent && row?.content == nil && row?.reactions.isEmpty == true && row?.editCount == 0)
        // Later edits and reactions are dropped; a redelivered original is a duplicate.
        #expect({ l.ingest(bens(e, seq: 6, .editText(target: m, text: "again"))) == .dropped }())
        #expect({ l.ingest(bens(cid(6), seq: 7, .reaction(target: m, targetAuthor: ben, emoji: "👍", remove: false))) == .dropped }())
        #expect({ l.ingest(bens(m, seq: 8, text("oops"))) == .duplicate }())
        #expect(l.messages[key(ben, m)] == row)

        // An own unsend erases at once. Never POSTed: cancelled, nothing is sent. Sealed: kept
        // until answered, and no answer, refusal or copy brings the content or another state back.
        var o = ledger()
        o.send(clientID: m, body: text("draft"), sentAt: now)
        o.sendUnsend(clientID: u, target: m)
        #expect(o.outbox.isEmpty && o.messages[key(me, m)]?.state == .unsent)
        var s = ledger()
        s.send(clientID: m, body: text("sent"), sentAt: now)
        s.markSealed(m)
        s.sendEffect(clientID: e, kind: .edit, target: key(me, m))
        s.sendUnsend(clientID: u, target: m)
        #expect(s.outbox[m] != nil && s.outbox[u]?.kind == .unsend && s.outbox[e] == nil)
        for answer in [L.Answer.refused, .expired, .accepted(seq: 5)] {
            var t = s
            t.answer(m, answer)
            #expect(t.messages[key(me, m)]?.state == .unsent && t.messages[key(me, m)]?.content == nil && t.outbox[m] == nil)
            t.retry(m, newClientID: cid(40))
            #expect(t.messages[key(me, cid(40))] == nil)
        }
        #expect({ s.ingest(mine(m, seq: 5, text("sent"))) == .applied }())
        #expect(s.messages[key(me, m)]?.state == .unsent && s.messages[key(me, m)]?.content == nil && s.messages[key(me, m)]?.seq == 5)
        #expect({ s.ingest(mine(u, seq: 6, .unsend(target: m, targetSeq: 5, previous: nil))) == .dropped }())
    }

    @Test func editsReactionsAndParkedEffects() {
        var l = ledger()
        let m = cid(1)
        // An edit that arrives before its target is parked, then applied when the target is inserted.
        #expect({ l.ingest(bens(cid(2), seq: 3, .editText(target: m, text: "v2"))) == .parked }())
        #expect({ l.ingest(bens(m, seq: 2, text("v1"))) == .applied }())
        #expect(l.messages[key(ben, m)]?.content == text("v2") && l.messages[key(ben, m)]?.history == [text("v1")])
        // Only the author edits: Ana's "edit" of Ben's message names a message of hers that does not exist.
        #expect({ l.ingest(mine(cid(3), seq: 4, .editText(target: m, text: "hacked"), device: myOther)) == .parked }())
        #expect(l.messages[key(ben, m)]?.content == text("v2"))
        // A text edit with a lower seq than one applied changes no text and still counts.
        #expect({ l.ingest(bens(cid(4), seq: 1, .editText(target: m, text: "late"))) == .applied }())
        #expect(l.messages[key(ben, m)]?.content == text("v2") && l.messages[key(ben, m)]?.editCount == 2)
        // The window is 15 minutes by the edit's own time; the count is 5.
        #expect({ l.ingest(bens(cid(5), seq: 5, .editText(target: m, text: "x"), at: now + 15 * 60_000 + 1)) == .dropped }())
        for n in 0..<3 { #expect(l.ingest(bens(cid(UInt16(10 + n)), seq: UInt64(6 + n), .editText(target: m, text: "e\(n)"))) == .applied) }
        #expect({ l.ingest(bens(cid(20), seq: 20, .editText(target: m, text: "sixth"))) == .dropped }())
        #expect(l.messages[key(ben, m)]?.content == text("e2") && l.messages[key(ben, m)]?.editCount == 5)

        // Reactions: the higher seq wins; a removal keeps its seq so an older one cannot return.
        let t = key(ben, m)
        _ = l.ingest(mine(cid(30), seq: 30, .reaction(target: m, targetAuthor: ben, emoji: "👍", remove: false), device: myOther))
        _ = l.ingest(mine(cid(31), seq: 32, .reaction(target: m, targetAuthor: ben, emoji: "👍", remove: true), device: myOther))
        #expect({ l.ingest(mine(cid(32), seq: 31, .reaction(target: m, targetAuthor: ben, emoji: "❤️", remove: false), device: myOther)) == .dropped }())
        #expect(l.messages[t]?.reactions[me] == L.Reaction(emoji: nil, seq: 32))

        // card_data: once, only for a card with only its address, the same address, within 24 h.
        func card(_ url: String, title: String? = nil) -> CardData {
            guard case .card(let c, _) = try! Body.parse(Data((#"{"t":"card","url":""# + url + "\"" + (title.map { #","title":""# + $0 + "\"" } ?? "") + "}").utf8)) else { fatalError() }
            return c
        }
        let c = cid(40)
        _ = l.ingest(bens(c, seq: 40, .card(card("https://a.example/1"), text: nil)))
        #expect({ l.ingest(bens(cid(41), seq: 41, .editCard(target: c, card("https://b.example/2", title: "T")))) == .dropped }())
        #expect({ l.ingest(bens(cid(42), seq: 42, .editCard(target: c, card("https://a.example/1", title: "T")))) == .applied }())
        #expect({ l.ingest(bens(cid(43), seq: 43, .editCard(target: c, card("https://a.example/1", title: "U")))) == .dropped }())
        #expect(l.messages[key(ben, c)]?.editCount == 0 && l.messages[key(ben, c)]?.content == .card(card("https://a.example/1", title: "T"), text: nil))
    }

    @Test func placeholdersResendsAndTheirRefusals() {
        var l = ledger()
        let m = cid(1)
        #expect({ l.ingestUndecryptable(claimedSender: ben, claimedDevice: benDevice, clientID: m, seq: 5, nowMs: now) }())
        #expect(l.messages[key(ben, m)]?.isPlaceholder == true && l.replay.isEmpty)
        // (d) not made twice; (c) own device; (b) too old; (a) already a message; (e) at or below the cutoff.
        #expect({ !l.ingestUndecryptable(claimedSender: ben, claimedDevice: benDevice, clientID: m, seq: 6, nowMs: now) }())
        #expect({ !l.ingestUndecryptable(claimedSender: me, claimedDevice: myDevice, clientID: cid(2), seq: 7, nowMs: now) }())
        #expect({ !l.ingestUndecryptable(claimedSender: ben, claimedDevice: benDevice, clientID: cid(3, at: now - 62 * 86_400_000), seq: 8, nowMs: now) }())
        #expect({ !l.ingestUndecryptable(claimedSender: ben, claimedDevice: benDevice, clientID: id(7), seq: 8, nowMs: now) }())
        _ = l.ingest(bens(cid(4), seq: 9, text("here")))
        #expect({ !l.ingestUndecryptable(claimedSender: ben, claimedDevice: id(0x29), clientID: cid(4), seq: 10, nowMs: now) }())
        // An effect never targets a placeholder: it parks.
        #expect({ l.ingest(bens(cid(5), seq: 11, .reaction(target: m, targetAuthor: ben, emoji: "👍", remove: false))) == .parked }())

        func resend(_ client: ID16, original: ID16, _ inner: String, seq: UInt64, device: ID16? = nil, class c: EnvelopeClass = .message, notify: Notify = .normal) -> L.Incoming {
            .init(sender: ben, senderDevice: device ?? benDevice, clientID: client, seq: seq, sentAt: now, body: .resend(.init(
                clientID: original, senderTs: Identifiers.clientIDTimestamp(original)!, membershipVersion: 1, envelopeClass: c, notify: notify,
                reply: nil, body: Data(inner.utf8)
            )))
        }
        let inner = #"{"t":"text","text":"recovered"}"#
        // From another device, with an invalid inner body, outside the matrix, or for an id with
        // no placeholder: dropped, and nothing is written.
        let before = l
        #expect({ l.ingest(resend(cid(20), original: m, inner, seq: 20, device: id(0x29))) == .ignored }())
        #expect({ l.ingest(resend(cid(21), original: m, #"{"t":"text","text":""}"#, seq: 21)) == .ignored }())
        #expect({ l.ingest(resend(cid(22), original: m, inner, seq: 22, class: .control, notify: .none)) == .ignored }())
        #expect({ l.ingest(resend(cid(23), original: cid(4), inner, seq: 23)) == .ignored }())
        #expect(l.messages == before.messages && l.replay == before.replay && l.failures == before.failures)
        // It fills the placeholder under the original id, time and seq, releases the parked
        // reaction, and writes the original's key: the original, arriving late, is a duplicate.
        #expect({ l.ingest(resend(cid(24), original: m, inner, seq: 24)) == .applied }())
        let row = l.messages[key(ben, m)]
        #expect(row?.content == text("recovered") && row?.seq == 5 && row?.isPlaceholder == false && row?.reactions[ben]?.emoji == "👍")
        #expect({ l.ingest(bens(m, seq: 25, text("recovered"))) == .duplicate }())
        #expect({ l.ingest(resend(cid(26), original: m, inner, seq: 26)) == .ignored }())

        // A placeholder deleted with its conversation: no key, the failure row stays, no second
        // placeholder, and a resend for it is dropped. The message itself, later, is new (L2).
        var d = ledger()
        _ = d.ingestUndecryptable(claimedSender: ben, claimedDevice: benDevice, clientID: m, seq: 5, nowMs: now)
        _ = d.deleteConversation()
        #expect(d.replay.isEmpty && d.messages.isEmpty)
        #expect({ !d.ingestUndecryptable(claimedSender: ben, claimedDevice: benDevice, clientID: m, seq: 9, nowMs: now) }())
        #expect({ d.ingest(resend(cid(30), original: m, inner, seq: 10)) == .ignored }())
        #expect({ d.ingest(bens(m, seq: 11, text("recovered"))) == .applied }())

        // A recovered effect is applied at the original row's seq.
        var e = ledger()
        _ = e.ingest(bens(cid(40), seq: 1, text("t")))
        _ = e.ingestUndecryptable(claimedSender: ben, claimedDevice: benDevice, clientID: cid(41), seq: 2, nowMs: now)
        _ = e.ingest(bens(cid(42), seq: 3, .editText(target: cid(40), text: "newer")))
        let edit = #"{"t":"edit","target":""# + cid(40).uuidString + #"","mode":"text","text":"older"}"#
        #expect({ e.ingest(resend(cid(43), original: cid(41), edit, seq: 4, class: .control, notify: .none)) == .applied }())
        #expect(e.messages[key(ben, cid(40))]?.content == text("newer") && e.messages[key(ben, cid(40))]?.editCount == 2)
        #expect(e.messages[key(ben, cid(41))] == nil)
    }

    @Test func reviewRound1Cases() {
        // A text edit applies to the text beside a card, before or after its enrichment.
        var l = ledger()
        func card(_ title: String?) -> CardData {
            guard case .card(let c, _) = try! Body.parse(Data((#"{"t":"card","url":"https://a.example/1""# + (title.map { #","title":""# + $0 + "\"" } ?? "") + "}").utf8)) else { fatalError() }
            return c
        }
        let c = cid(1)
        _ = l.ingest(bens(c, seq: 1, .card(card(nil), text: "look")))
        #expect({ l.ingest(bens(cid(2), seq: 2, .editCard(target: c, card("T")))) == .applied }())
        #expect({ l.ingest(bens(cid(3), seq: 3, .editText(target: c, text: "see"))) == .applied }())
        #expect(l.messages[key(ben, c)]?.content == .card(card("T"), text: "see") && l.messages[key(ben, c)]?.editCount == 1)

        // A row that did not open and was an effect: when it opens, its placeholder goes.
        let e = cid(4)
        #expect({ l.ingestUndecryptable(claimedSender: ben, claimedDevice: benDevice, clientID: e, seq: 4, nowMs: now) }())
        #expect({ l.ingest(bens(e, seq: 5, .reaction(target: c, targetAuthor: ben, emoji: "👍", remove: false))) == .applied }())
        #expect(l.messages[key(ben, e)] == nil && l.failures.isEmpty && l.messages[key(ben, c)]?.reactions[ben]?.emoji == "👍")

        // An edit that failed at seq 10 and opens at seq 30, after a newer edit at seq 20: it
        // applies at its original seq, so the newer text stays.
        var o = ledger()
        _ = o.ingest(bens(cid(20), seq: 9, text("v0")))
        _ = o.ingestUndecryptable(claimedSender: ben, claimedDevice: benDevice, clientID: cid(21), seq: 10, nowMs: now)
        _ = o.ingest(bens(cid(22), seq: 20, .editText(target: cid(20), text: "newer")))
        #expect({ o.ingest(bens(cid(21), seq: 30, .editText(target: cid(20), text: "older"))) == .applied }())
        #expect(o.messages[key(ben, cid(20))]?.content == text("newer") && o.messages[key(ben, cid(20))]?.editCount == 2)

        // Two accounts' placeholders with one client id: filling one leaves the other's failure row.
        let shared = cid(5)
        #expect({ l.ingestUndecryptable(claimedSender: ben, claimedDevice: benDevice, clientID: shared, seq: 6, nowMs: now) }())
        #expect({ l.ingestUndecryptable(claimedSender: id(3), claimedDevice: id(0x31), clientID: shared, seq: 7, nowMs: now) }())
        #expect({ l.ingest(bens(shared, seq: 8, text("ben's"))) == .applied }())
        #expect(l.failures == [L.FailureKey(sender: id(3), senderDevice: id(0x31), clientID: shared): true])
        #expect(l.messages[key(id(3), shared)]?.isPlaceholder == true)
    }

    @Test func retryWritesTheOldKey() {
        var l = ledger()
        let m = cid(1), again = cid(2)
        l.send(clientID: m, body: text("x"), sentAt: now)
        l.markSealed(m)
        l.answer(m, .expired)
        #expect(l.messages[key(me, m)]?.state == .failed)
        l.retry(m, newClientID: again)
        #expect(l.messages[key(me, m)] == nil && l.messages[key(me, again)]?.state == .queued && l.outbox[again] != nil)
        // A late copy of the old send cannot add a second bubble.
        #expect({ l.ingest(mine(m, seq: 9, text("x"))) == .duplicate && l.messages.count == 1 }())
        // Stale membership: back to ready, resealed with the same client id.
        l.markSealed(again)
        l.answer(again, .reseal)
        #expect(l.outbox[again]?.state == .ready)
    }

    // MARK: property tests

    /// Random reorders, replays and renumbers of the same envelopes, with deletions, unsends and
    /// answers mixed in: never a double apply (I2), never a resurrection (I3, I4), and the stored
    /// content never depends on the outbox (I5).
    @Test(arguments: 0..<60)
    func randomSchedulesKeepTheInvariants(seed: Int) {
        var rng = SeededRNG(UInt64(seed))
        var l = ledger()
        var twin = ledger()  // the same script, with every outbox row removed before each step
        var compareTwin = true
        var envelopes = [L.Incoming]()
        var applied = [ReplayKey: Int]()
        var deleted = Set<L.MessageKey>()
        var unsent = Set<L.MessageKey>()
        var ownMessages = [ID16](), allMessages = [L.MessageKey]()
        var seq: UInt64 = 0
        var next: UInt16 = 0
        func fresh() -> ID16 { next += 1; return cid(next) }

        func checkInvariants(_ step: String) {
            for (k, m) in l.messages {
                if let s = m.seq { #expect(s > l.clearedSeq, "I3 seq at or below cleared_seq after \(step), seed \(seed)") }
                #expect(!deleted.contains(k), "I3 deleted message returned after \(step), seed \(seed)")
                if m.state == .unsent {
                    unsent.insert(k)
                    #expect(m.content == nil && m.reactions.isEmpty && m.editCount == 0 && m.history.isEmpty, "I4 after \(step), seed \(seed)")
                }
            }
            for k in unsent { if let m = l.messages[k] { #expect(m.state == .unsent, "I4 left state 4 after \(step), seed \(seed)") } }
            #expect(applied.values.allSatisfy { $0 <= 1 }, "I2 after \(step), seed \(seed)")
        }
        func content(_ x: L) -> [L.MessageKey: [String]] {
            x.messages.mapValues { m in
                ["\(String(describing: m.content))", "\(m.editCount)", "\(m.history)", "\(m.state == .unsent)", "\(m.reactions.keys.sorted().map { "\($0)\(String(describing: m.reactions[$0]))" })"]
            }
        }
        func deliver(_ e: L.Incoming) {
            let live = Set(l.messages.filter { !$0.value.isPlaceholder }.keys)
            let outcome = l.ingest(e)
            if outcome != .duplicate, outcome != .ignored { applied[e.replayKey, default: 0] += 1 }
            deleted.formUnion(live.subtracting(l.messages.keys))
            twin.wipeOutboxForTesting()
            _ = twin.ingest(e)
        }

        for step in 0..<120 {
            switch Int.random(in: 0..<12, using: &rng) {
            case 0, 1:  // someone sends a message
                seq += UInt64.random(in: 1...3, using: &rng)
                let own = Bool.random(using: &rng)
                let c = fresh()
                let e = own ? mine(c, seq: seq, text("m\(step)"), device: Bool.random(using: &rng) ? myDevice : myOther) : bens(c, seq: seq, text("m\(step)"))
                if own, e.senderDevice == myDevice {
                    l.send(clientID: c, body: e.body, sentAt: now)
                    twin.send(clientID: c, body: e.body, sentAt: now)
                    ownMessages.append(c)
                    if Bool.random(using: &rng) { l.markSealed(c) }
                }
                allMessages.append(key(e.sender, c))
                envelopes.append(e)
            case 2:  // an edit, a reaction or an unsend of an existing message
                guard let target = allMessages.randomElement(using: &rng) else { continue }
                seq += 1
                let c = fresh()
                let body: Body = switch Int.random(in: 0..<4, using: &rng) {
                case 0: .unsend(target: target.clientID, targetSeq: 1, previous: nil)
                case 1: .reaction(target: target.clientID, targetAuthor: target.author, emoji: "👍", remove: Bool.random(using: &rng))
                default: .editText(target: target.clientID, text: "e\(step)")
                }
                let own = Bool.random(using: &rng)
                envelopes.append(own ? mine(c, seq: seq, body, device: myOther) : bens(c, seq: seq, body))
            case 3, 4, 5, 6:  // the server delivers something: in order, again, or under a new seq
                guard var e = envelopes.randomElement(using: &rng) else { continue }
                if Bool.random(using: &rng) {
                    seq += 1
                    e = .init(sender: e.sender, senderDevice: e.senderDevice, clientID: e.clientID, seq: Bool.random(using: &rng) ? seq : UInt64.random(in: 1...max(1, seq), using: &rng), sentAt: e.sentAt, body: e.body)
                }
                deliver(e)
            case 7:  // an answer for an own send, in any order with its copy
                guard let c = ownMessages.randomElement(using: &rng) else { continue }
                let answer: L.Answer = [.accepted(seq: UInt64.random(in: 1...max(1, seq), using: &rng)), .refused, .reseal, .expired].randomElement(using: &rng)!
                if answer != .reseal { compareTwin = compareTwin && l.messages[key(me, c)] == nil }
                let live = Set(l.messages.keys)
                l.answer(c, answer)
                deleted.formUnion(live.subtracting(l.messages.keys))
            case 8:  // the user unsends an own message
                guard let c = ownMessages.randomElement(using: &rng) else { continue }
                l.sendUnsend(clientID: fresh(), target: c)
                twin.sendUnsend(clientID: fresh(), target: c)
            case 9:  // the user deletes the conversation
                guard Int.random(in: 0..<4, using: &rng) == 0 else { continue }
                deleted.formUnion(l.messages.filter { !$0.value.isPlaceholder }.keys)
                _ = l.deleteConversation()
                twin.wipeOutboxForTesting()
                _ = twin.deleteConversation()
                compareTwin = false  // the cutoff includes answers the twin never saw
            case 10:  // a row that does not open, with claimed fields
                guard let e = envelopes.randomElement(using: &rng) else { continue }
                seq += 1
                _ = l.ingestUndecryptable(claimedSender: e.sender, claimedDevice: e.senderDevice, clientID: e.clientID, seq: seq, nowMs: now)
                _ = twin.ingestUndecryptable(claimedSender: e.sender, claimedDevice: e.senderDevice, clientID: e.clientID, seq: seq, nowMs: now)
            default:  // Retry of a failed own message
                guard let c = ownMessages.randomElement(using: &rng), l.messages[key(me, c)]?.state == .failed else { continue }
                let n = fresh()
                l.retry(c, newClientID: n)
                deleted.insert(key(me, c))
                ownMessages.append(n)
                compareTwin = false
            }
            checkInvariants("step \(step)")
        }
        // Every envelope delivered at least once more, in a shuffled order: still nothing twice.
        for e in envelopes.shuffled(using: &rng) { deliver(e) }
        checkInvariants("final replay")
        if compareTwin { #expect(content(l) == content(twin), "I5 seed \(seed)") }
    }

    /// I1: two devices that commit the same rows in the same order store the same content,
    /// whichever of them authored what.
    @Test(arguments: 0..<20)
    func twoDevicesOfOneAccountConverge(seed: Int) {
        var rng = SeededRNG(UInt64(1000 + seed))
        var phone = L(ownAccount: me, ownDevice: myDevice), pad = L(ownAccount: me, ownDevice: myOther)
        var rows = [L.Incoming]()
        var messages = [L.MessageKey]()
        for n in 1...60 {
            let c = cid(UInt16(n))
            let sender = Int.random(in: 0..<3, using: &rng)
            let device = [myDevice, myOther, benDevice][sender]
            let account = sender == 2 ? ben : me
            let body: Body
            if let target = messages.randomElement(using: &rng), Int.random(in: 0..<3, using: &rng) > 0 {
                body = switch Int.random(in: 0..<5, using: &rng) {
                case 0: .unsend(target: target.clientID, targetSeq: 1, previous: nil)
                case 1, 2: .reaction(target: target.clientID, targetAuthor: target.author, emoji: ["👍", "❤️"].randomElement(using: &rng)!, remove: Bool.random(using: &rng))
                default: .editText(target: target.clientID, text: "e\(n)")
                }
                if sender == 0 { phone.sendEffect(clientID: c, kind: .edit, target: target) }
                if sender == 1 { pad.sendEffect(clientID: c, kind: .edit, target: target) }
            } else {
                body = text("m\(n)")
                messages.append(key(account, c))
                if sender == 0 { phone.send(clientID: c, body: body, sentAt: now) }
                if sender == 1 { pad.send(clientID: c, body: body, sentAt: now) }
            }
            rows.append(.init(sender: account, senderDevice: device, clientID: c, seq: UInt64(n), sentAt: now, body: body))
        }
        for r in rows {
            // Answers arrive in any order relative to the rows.
            if Bool.random(using: &rng) { phone.answer(r.clientID, .accepted(seq: r.seq)) }
            _ = phone.ingest(r)
            _ = pad.ingest(r)
            if Bool.random(using: &rng) { pad.answer(r.clientID, .accepted(seq: r.seq)) }
        }
        #expect(phone.messages == pad.messages, "I1 seed \(seed)")
        #expect(phone.outbox.isEmpty && pad.outbox.isEmpty)
    }
}
