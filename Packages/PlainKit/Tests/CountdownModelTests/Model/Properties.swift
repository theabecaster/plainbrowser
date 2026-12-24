// The owner's invariants as executable properties. Three kinds:
// - always: hold in every reachable state;
// - quiescent: hold whenever a phone's Plain is running and has nothing left to do (the pass
//   converged): its effects then equal what the rules of §13 say, from durable facts (G14);
// - eventual: hold after every pending push, read, dispatch and step has run (`completed`).
// Each failure names the property; the explorer attaches the trace that reached it. Where a
// property restates a rule the reducer also applies, it is written separately on purpose: the
// property is the rule, the reducer the mechanism.

struct Failure: Hashable, Sendable, CustomStringConvertible {
    var property: String
    var phone: Int
    var detail: String
    var description: String { "\(property) (p\(phone)): \(detail)" }
}

/// What the model assumes (§15 C14 and iOS), each with its device check.
enum Assumptions {
    static let list: [(String, String)] = [
        ("C14 a, c", "An update at the stamp a card already shows is applied and redraws the view from the App Group record as it is now (the app-only half passed 2026-12-10 for local cards; for a pushed card, the channel half)."),
        ("C14 b, d", "A write with a stamp older than the card's is ignored and leaves the card's content as it was, in either arrival order of a push and an app write (passed for app writes; the channel half for pushes)."),
        ("C14 e", "Plain's end ends any card whatever its stamp (passed for local cards; the channel half for a channel-backed card)."),
        ("C14 f", "A push-to-start delivered after the channel stored a newer message gets that message (explored both ways: `lateStartGetsStoredEnd`)."),
("C15", "Not assumed: P2c showed no redraw at the `staleDate` within 15 s, screen on. C15 asks whether a screen wake redraws a stale card; until then the stale date only hides buttons at the next redraw."),
        ("iOS", "A pending interval request fires at its moment unless removed; removal and delivery are atomic; reboot keeps pending requests and ends live cards; turning Live Activities off ends the app's cards; a request delivered with notifications off rings nothing."),
        ("server", "The server folds the same events with the same checks (§13.5), stamps only grow, and an end, once published, is final. Its internals (pool, repairs, quotas) are not in this model: the Go tests cover them."),
    ]
}

extension World {
    // MARK: Always

    func alwaysFailures(_ cfg: Config) -> [Failure] {
        var out: [Failure] = []
        for p in phones.indices {
            let ph = phones[p]
            // A second ring only with a witness of a stated R1 ordering (§13.9).
            if ph.rings - ph.orphanRings - ph.lateRemovalRings > 1 {
                out.append(Failure(property: "ringsAtMostOnce", phone: p, detail: "rings \(ph.rings) (G8)"))
            }
            // An unmatched pushed card never draws buttons: the view has no record for its key, so
            // a card button on a countdown this phone does not hold cannot send anything (§13.7).
            let held = replay(ph.stored, cfg).held
            for c in ph.cards where (c.stray || !held) && c.drawn.buttons {
                out.append(Failure(property: "unmatchedCardSendsNothing", phone: p, detail: "card \(c.id) of a countdown not held draws buttons"))
            }
            // Owner, 2026-12-11: after a Can't, no countdown card on that phone. No card appears
            // while the stop holds, and every card live when it was taken is already being ended
            // (its end call made, which the system applies whatever happens to Plain).
            if let how = ph.cardAfterCant {
                out.append(Failure(property: "noCardAfterCant", phone: p, detail: how))
            }
            // Round 7: and gone, not only being ended, within one tick of the later of the Can't and
            // the first finished pass of a running Plain after the card appeared.
            // Round 12: the stop and its moment are the oracle's (the Can't in the tap log, taken
            // at `takenAt`), never the reducer's `stopLc`; the exemptions are ghosts written at
            // the card's events (`checked`, `appearedAt`, `endCallIssued`).
            let stopLc = expectedStopLc(p, cfg)
            if let s = stopLc {
                let stopAt = stopTakenAt(p, s)
                for c in cardsOfR(p) where c.checked && server.now > max(c.checkedAt, stopAt) + 1 {
                    out.append(Failure(property: "noCardAfterCant", phone: p,
                                       detail: "card \(c.id) still live at \(server.now), more than a tick after the Can't and Plain's pass"))
                }
                // A card Plain has not seen yet goes within a tick while Plain runs without a break:
                // only a killed or suspended wake, or a phone locked since a restart, keeps it longer (R5).
                for c in cardsOfR(p) where !c.checked && runs(p)
                    && server.now > max(c.appearedAt, ph.runningSince, stopAt) + 1 {
                    out.append(Failure(property: "noCardAfterCant", phone: p,
                                       detail: "card \(c.id) still live at \(server.now) while Plain ran since \(ph.runningSince)"))
                }
            }
            if stopLc != nil {
                // R5 (owner-accepted): a pushed card that appeared after the Can't may stay only
                // until the first pass of a running Plain finishes (`checked`); then it is ending
                // (its end call issued, written by `pushA`).
                for c in cardsOfR(p) where !c.endCallIssued && !(c.pushed && !c.checked) {
                    out.append(Failure(property: "noCardAfterCant", phone: p, detail: "card \(c.id) is live, not being ended, after the Can't"))
                }
            }
            // The answer shown follows history in every state, before any reconnect (T, round 4).
            if ph.account == .r, !ph.signOutOpen, let want = expectedSelection(p, cfg), selection(p, cfg).0 != want {
                out.append(Failure(property: "answerCorrect", phone: p, detail: "shows \(selection(p, cfg).0), the history says \(want)"))
            }
            // An action that turned out to answer nothing never reached the server (V, round 4).
            for m in ph.tapLog where fate(m, cfg) == .notMade && ph.sentLcs.contains(m.lc) {
                out.append(Failure(property: "ignoredAnswerNeverSent", phone: p, detail: "action \(m.lc) answered nothing and was sent"))
            }
            // A card drawn at or after its stale date shows no buttons (the view reads `isStale`).
            for c in ph.cards where c.drawn.buttons && c.drawnWall >= c.staleWall {
                out.append(Failure(property: "staleHidesButtons", phone: p, detail: "card \(c.id) was drawn stale with buttons"))
            }
            // Round 10: from the trace, never the reducer's own order fields.
            if let m = ph.tapLog.first(where: { $0.drained != nil && !$0.readFirst }) {
                out.append(Failure(property: "tapValidatedAfterItsRead", phone: p, detail: "tap \(m.lc) was validated before a read that began after it finished (§13.7)"))
            }
            if ph.trace.unmatchedEndedEarly {
                out.append(Failure(property: "unmatchedKeptUntilRead", phone: p, detail: "an unmatched pushed card was ended before a qualifying read (row 8)"))
            }
            // Each answer action reaches the server at most once, with the value tapped (round 6:
            // checked against the tap as it arrived, never against what the phone later recorded).
            var sent = Set<Int>()
            for e in server.log {
                if case .answer(let v, let q, let lc) = e.kind, q == p {
                    if !sent.insert(lc).inserted {
                        out.append(Failure(property: "answerSentOnce", phone: p, detail: "action \(lc) is in the server's log twice"))
                    }
                    if let a = ph.arrivals.first(where: { $0.lc == lc }), a.value != v {
                        out.append(Failure(property: "answerIsTheTap", phone: p, detail: "action \(lc) reached the server as \(v), the tap was \(a.value)"))
                    } else if !ph.arrivals.contains(where: { $0.lc == lc }) {
                        out.append(Failure(property: "answerIsTheTap", phone: p, detail: "action \(lc) reached the server with no tap"))
                    }
                }
            }
            // Taps are taken in the order they arrived (round 6), each at most once.
            if zip(ph.taken, ph.taken.dropFirst()).contains(where: { $0 >= $1 }) {
                out.append(Failure(property: "tapsTakenInOrder", phone: p, detail: "taken \(ph.taken)"))
            }
            if let r = ph.badRing {
                out.append(Failure(property: "noRingAfterStopOrCancel", phone: p, detail: r))
            }
            if ph.badTap {
                out.append(Failure(property: "tapShowsAtOnce", phone: p, detail: "the record did not show the tap right after it"))
            }
            if ph.badClock {
                out.append(Failure(property: "serverNowNeverBack", phone: p, detail: "server now went back in one boot session (G2)"))
            }
            let mine = cardsOfR(p)
            // One pushed card per countdown always (one start per device, §13.5 step 3). More than
            // one card only while Plain's pass ends the extras (a pushed card over a local one, a
            // local start that landed after its process died): checked when the pass converged.
            if mine.filter(\.pushed).count > 1 {
                out.append(Failure(property: "atMostOneCardPerCountdown", phone: p, detail: "\(mine.count) cards live"))
            }
            // Round 9: consumed stays consumed (G8): no record leaves it, and no add is made after,
            // across crashes, extensions and sign-out (an add already made is R1's).
            // Round 10: from the trace of the record's writes and the calls issued.
            if ph.trace.addAfterConsumed {
                out.append(Failure(property: "consumedStaysConsumed", phone: p, detail: "an add was made after the reminder was consumed"))
            }
            if ph.trace.leftConsumed {
                out.append(Failure(property: "consumedStaysConsumed", phone: p, detail: "the record left consumed: \(ph.rem)"))
            }
            // Round 12: consumed only for a cause written at its event (a ring or fire, a drop, the
            // NSE's mark, R1b's unrecorded removal, a fire moment past, the late grace), judged by
            // the oracle at the write, never the reducer's own reason.
            if ph.trace.consumed, ph.trace.consumedWhy == nil {
                out.append(Failure(property: "consumedStaysConsumed", phone: p, detail: "the record was written consumed with no cause"))
            }
            // L8 (round 8): a pushed card shows only what the server's channel published; Plain
            // never writes the encrypted fold's time into it (it may only end it).
            for c in mine where c.pushed && !server.contents.contains(c.content) {
                out.append(Failure(property: "pushedTimeFromServer", phone: p,
                                   detail: "pushed card \(c.id) shows \(c.content.e), never published by the server"))
            }
            // The tap's answer reaches every card live at the tap once the lock is free and the
            // fast path ran (after a crash: once the next process's first pass ran).
            if runs(p), !ph.fastRedraw, ph.fastOp == nil, ph.lock == nil, ph.record != nil {
                for c in mine where ph.tapCards.contains(c.id) && c.drawn.rev < ph.tapRev && !ph.redrawPending.contains(c.id) {
                    out.append(Failure(property: "tapDrawnAtOnce", phone: p,
                                       detail: "card \(c.id) draws revision \(c.drawn.rev), the tap wrote \(ph.tapRev)"))
                }
            }
            // A stop acts at once: while Plain is not running (a running Plain removes next,
            // instant), no request is pending under the stop. Round 12: the stop is the oracle's,
            // and each exemption is a witness of a stated ordering (§13.9) written by ghost code at
            // its events, never a field the reducer decides (its stop intents, op kinds, record):
            // R1 (1) a removal issued that iOS has not applied (`removalsOut`, counted at the
            // issue and the landing); R1 (2) a request iOS added that no running Plain has seen
            // since (`checked` false: written false at the landing, true at the add's result or a
            // pass with no continuation waiting); an add that was on its way when the stop was
            // taken (its op begun or its call out, written by the Can't's intake and carried to
            // the landing) whose continuation still waits to make its second mark check (§13.3);
            // R1 (3) the crash event found the request pending while a ring would be wrong
            // (`ringWrong`, the oracle) and no removal issued for it (`diedOwing`).
            if stopLc != nil, let r = ph.request, !runs(p) {
                let addOnItsWay = r.inFlightAtStop && r.waiter
                if ph.trace.removalsOut == 0, r.checked, !addOnItsWay, !r.diedOwing {
                    out.append(Failure(property: "stopActsAtOnce", phone: p, detail: "a request is pending under the stop with no witness of R1"))
                }
            }
            // The same for cards: while Plain is not running, every card of the countdown under
            // the stop has its end issued (the stop's intake issues the ends of the cards live then;
            // a card that appeared later is ended by the first pass that sees it: `endIssued`,
            // written where Plain decides an end or makes its call), except one that appeared (a
            // local start that landed late, a push-to-start) with no pass of a running Plain
            // finished since (residual R5: `checked` false: killed, suspended, or before the first
            // unlock).
            if stopLc != nil, !runs(p) {
                for c in mine where c.checked && !c.endIssued && !c.endCallIssued {
                    out.append(Failure(property: "stopActsAtOnce", phone: p, detail: "card \(c.id) is live under the stop and Plain has not ended it"))
                }
            }
            // An ended countdown never shows as running once the server's zero update reached the
            // phone (tier B, no process needed). Stated residual R3 (§13.8): before that, and on a
            // local card, the card keeps its buttons until Plain runs.
            let allDelivered = server.contentInFlight[p] == 0 && !server.startInFlight[p]
            for c in ph.cards where c.pushed && !c.missedContent && allDelivered
                && showsButtons(p, c) && server.now > c.content.e {
                out.append(Failure(property: "endedShowsEnded", phone: p,
                                   detail: "card \(c.id) shows buttons at \(server.now), its end is \(c.content.e)"))
            }
            // Hide acts at once (§13.9): no card draws the words of a hidden message once the Hide's
            // redraws ran, except R4 (Plain died before them; counted by `hideResidual`).
            if replay(ph.stored, cfg).hidden, !ph.hideResidual {
                let redrawing = runs(p) && (ph.fastRedraw || ph.fastOp != nil || ph.lock != nil || !ph.redrawPending.isEmpty
                                            || queueWork(p, cfg) != nil || ph.op != nil)
                for c in mine where c.drawn.words == .full && !redrawing {
                    out.append(Failure(property: "hiddenWordsNeverShown", phone: p, detail: "card \(c.id) draws the words of a hidden message"))
                }
            }
        }
        // Only a countdown-wide fact ends the shared channel (§13.5): never R's leave or Delete
        // Conversation. Judged on the server's own row (L7, L8: its server parts, its end).
        if let last = server.contents.last, last.end {
            let f = server.row(cfg)
            if !(server.tornDown || f.state != .running || server.now >= f.end + cfg.settleAfter) {
                out.append(Failure(property: "channelEndOnlyCountdownWide", phone: 9, detail: "the channel ended for a target-only change"))
            }
        }
        if let r = sender.badRing { out.append(Failure(property: "noRingAfterStopOrCancel", phone: 9, detail: r)) }
        return out
    }

    // MARK: Quiescent

    func quiescent(_ p: Int, _ cfg: Config) -> Bool {
        let ph = phones[p]
        return runs(p) && ph.sampled && !ph.signOutOpen && !ph.removalInFlight && ph.waiting.isEmpty
            && ph.op == nil && ph.fastOp == nil && !ph.fastRedraw && ph.lock == nil && ph.nse == nil
            && ph.nCalls.isEmpty && ph.aCalls.isEmpty
            && !stopWork(p, cfg) && ph.journal.isEmpty && queueWork(p, cfg) == nil
    }

    func quiescentFailures(_ p: Int, _ cfg: Config) -> [Failure] {
        var out: [Failure] = []
        func fail(_ name: String, _ d: String) { out.append(Failure(property: name, phone: p, detail: d)) }
        let ph = phones[p]
        // Round 9 (§13.7): an action on the reminder's row that answered nothing takes the row.
        if ph.deliveredRow != nil, ph.tapLog.contains(where: { $0.fromRow && $0.acct == .r && fate($0, cfg) == .notMade }) {
            fail("rowGoesWhenActionAnswersNothing", "the reminder's row stays after its action answered nothing")
        }
        // Cards of another account than the one signed in never stay (any account).
        for c in ph.cards where c.a != ph.account { fail("cardOnlyForSignedInAccount", "card \(c.id) belongs to \(c.a), signed in as \(ph.account)") }
        guard ph.account == .r else {
            // Signed out, or another account: nothing of R's is left.
            if ph.request != nil { fail("signedOutClean", "R's reminder is pending") }
            if ph.deliveredRow != nil { fail("signedOutClean", "R's delivered reminder is shown") }
            if ph.record != nil { fail("signedOutClean", "R's App Group record is left") }
            return out
        }
        // Round 11: the account's settings this phone stored, from the oracle's own replay.
        // Round 12: the countdown too (held, end): the oracle's replay, never the reducer's fold.
        let acct = replay(ph.stored, cfg)
        let f = acct
        // Lead ruling 2026-12-13: a user who left a chat never keeps a live card for it (pushed or
        // local, held or not, stray or not; rule 13.4#8left).
        if !acct.member {
            for c in ph.cards where c.a == .r {
                fail("leftChatNoCard", "card \(c.id) is live after R left the chat")
            }
        }
        // A block this phone stored, made here or on another phone of the account, ends its
        // reminder, row and cards for the sender's countdown (§13.6, G11). Only for a countdown
        // it holds: a card of one it does not hold is unmatched, kept until a read (row 8).
        if acct.blocked, f.held {
            if ph.request != nil { fail("blockReachesEveryPhone", "a reminder is pending after this phone stored the account's block") }
            if ph.deliveredRow != nil { fail("blockReachesEveryPhone", "a delivered reminder stays after this phone stored the account's block") }
            for c in cardsOfR(p) { fail("blockReachesEveryPhone", "card \(c.id) is live after this phone stored the account's block") }
        }
        // Round 11 (§13.4 row 8): an unmatched pushed card that no qualifying read has reached
        // owes a read, so one can always come.
        // Round 12: whether or not S's send was accepted (a read before it returns no event and
        // still finishes); a read in flight from the trace. `readOwed` is the decision checked.
        if ph.trace.readStart == nil, !readOwed(p, cfg),
           let c = ph.cards.first(where: { $0.pushed && $0.a == .r && ($0.stray || !f.held) && ph.trace.fullReadDone < ($0.traceSeenLc ?? Int.max) }),
           c.traceSeenLc != nil {
            fail("unmatchedCardEnds", "card \(c.id) waits for a qualifying read and none is owed")
        }
        // Row 8: an unmatched pushed card goes once a qualifying read has reached the head (from
        // the trace: a read that began at or after the lc Plain first saw it).
        for c in ph.cards where c.pushed && (c.stray || !f.held) && ph.trace.fullReadDone >= (c.traceSeenLc ?? Int.max) {
            fail("unmatchedEndsAfterRead", "card \(c.id) is still live after a qualifying read (row 8)")
        }
        guard let n = now(p) else { return out }
        // The reminder equals the predicates. Round 12: Wants and Armable from history and the
        // trace (`historyWants`, `historyArmable`), never the reducer's predicates or its record.
        let wanted = historyWants(p, cfg) == true
        if let r = ph.request {
            if !wanted { fail("reminderOnlyWhileWanted", "a request is pending while Wants fails (cancelled, Can't, stop, cut, signed out)") }
            if ph.nseMark { fail("reminderOnlyWhileWanted", "a request is pending under an NSE mark") }
            if acct.hidden && !r.redacted { fail("hiddenWordsNeverShown", "an unredacted request is pending for a hidden message") }
            if n >= f.end + cfg.grace { fail("endedShowsEnded", "a request is pending past the late grace") }
            if ph.rem != .armed { fail("recordsMatchSystem", "a pending request is recorded \(ph.rem)") }
            if n < f.end, let fv = fireView(p), fv != f.end, !due(p) {
                fail("reminderAtTheEnd", "the request fires at \(fv), the end is \(f.end)")
            }
        } else if historyArmable(p, cfg) && !ph.nseMark {
            fail("reminderWhileWanted", "Armable holds and no request is pending")
        }
        // Round 12: a reminder that rang is consumed (G8): the outcome its fact requires.
        if ph.trace.rang, ph.rem != .consumed {
            fail("consumedStaysConsumed", "the reminder rang and its record is \(ph.rem)")
        }
        // The stop and the reminder against history (independent of the reducer's predicates).
        if stopActive(p) != expectedStop(p, cfg) {
            fail("stopMatchesHistory", "the stop is \(stopActive(p)), the history says \(expectedStop(p, cfg))")
        }
        if ph.request != nil, historyWants(p, cfg) == false {
            fail("reminderMatchesHistory", "a reminder is pending while the history says none is wanted")
        }
        // A newer local In or Late always lifts an older stop (§13.7), read or not. Round 12: the
        // In from the tap log and its fate (the oracle's), never the reducer's action list.
        if let s = ph.stopLc, ph.tapLog.contains(where: { m in
            m.acct == .r && m.lc > s && m.value.isInOrLate && fate(m, cfg) != .notMade && fate(m, cfg) != .waiting
        }) {
            fail("stopLiftedByNewerIn", "an In or Late after the stop (lc \(s)) left the stop in place")
        }
        // A void countdown answers nothing and starts nothing (§13.2, §13.6).
        if f.held, cfg.voidCountdown {
            if ph.actions.contains(where: { if case .sent = $0.sent { true } else { false } }) { fail("voidAnswersNothing", "an answer to a void countdown was sent") }
            if ph.request != nil { fail("voidAnswersNothing", "a reminder for a void countdown") }
            if cardsOfR(p).contains(where: { !$0.pushed }) { fail("voidAnswersNothing", "a local card for a void countdown") }
            if ph.stopMark { fail("voidAnswersNothing", "a stop from an unread Can't on a void countdown was kept") }
        }
        // The delivered row (§13.3 "Delivered rows"): only while Wants holds, before settle, at
        // the end it fired for, until the chat is opened, and never with the words of a hidden message.
        if let row = ph.deliveredRow {
            if ph.chatOpened { fail("deliveredRowOnlyWhileWanted", "a delivered reminder stays after the chat was opened") }
            if acct.hidden && row == .full { fail("hiddenWordsNeverShown", "a delivered reminder shows the words of a hidden message") }
            if !wanted { fail("deliveredRowOnlyWhileWanted", "a delivered reminder stays after Wants failed") }
            if n >= f.end + cfg.settleAfter { fail("deliveredRowOnlyWhileWanted", "a delivered reminder stays after settle") }
            if f.end > ph.deliveredEnd { fail("deliveredRowOnlyWhileWanted", "a delivered \"Now\" stays after a late extension") }
        }
        // Cards equal the predicates.
        let mine = cardsOfR(p)
        if mine.count > 1 { fail("atMostOneCardPerCountdown", "\(mine.count) cards live after the pass") }
        for c in mine {
            // Round 12: CardKept from history and the trace (gone as observed), never the reducer's.
            if f.held && !historyKept(p, pushed: c.pushed, cfg) { fail("cardOnlyWhileKept", "card \(c.id) is live while CardKept fails") }
            if !f.held && !c.pushed { fail("cardOnlyWhileKept", "a local card for a countdown not held") }
            if !c.pushed {
                if !c.verifiedAtStart { fail("localCardVerified", "card \(c.id) is not verified") }
                if c.content.e != f.end || c.content.z != (n >= f.end) {
                    fail("localCardFollowsFold", "card \(c.id) shows e \(c.content.e) z \(c.content.z), the fold says \(f.end)")
                }
            }
            // The stale date and the view's offset follow Plain's clock (a hand-set clock, a sample).
            if !c.content.z, let s = staleWallFor(p, c.content.e), s != c.staleWall {
                fail("staleDateFollowsClock", "card \(c.id) turns stale at wall \(c.staleWall), the end is at wall \(s)")
            }
        }
        if historyStartable(p, cfg) { fail("cardWhileStartable", "CardStartable holds and no card started") }
        // What the cards draw equals the record, and the record equals the selection.
        if f.held, !mine.isEmpty {
            if !recordMatches(p, cfg) { fail("recordFollowsFacts", "the App Group record is stale") }
            for c in mine where c.drawn != renderCard(p, staleWall: c.staleWall) {
                fail("cardDrawsRecord", "card \(c.id) draws \(c.drawn), the record is \(String(describing: ph.record))")
            }
        }
        if acct.hidden {
            for c in mine where c.drawn.words == .full { fail("hiddenWordsNeverShown", "card \(c.id) shows words for a hidden message") }
        }
        if !(f.held && f.running && n < f.end) {
            if ph.record?.buttons == true { fail("endedShowsEnded", "the record has buttons after the end") }
            for c in mine where c.drawn.buttons { fail("endedShowsEnded", "card \(c.id) draws buttons after the end") }
        }
        return out
    }

    /// S's phone, when its Plain runs and has nothing left to do.
    func senderQuiescentFailures(_ cfg: Config) -> [Failure] {
        guard cfg.senderPhone, senderRuns, !senderHasWork(cfg) else { return [] }
        var out: [Failure] = []
        func fail(_ name: String, _ d: String) { out.append(Failure(property: name, phone: 9, detail: d)) }
        let f = senderFold(cfg)
        let n = server.now
        let knowsAccepted = sender.stored & 1 != 0
        // S blocked R: R's face is dropped from S's card and reminder (P7).
        let names: Ans = f.answer.isInOrLate && !sender.blockedR ? f.answer : .none
        // S left the chat: a cut on S's devices that a rejoin does not lift (P16, R40).
        // Lead ruling 2026-12-13: holds for unheld folds too (including a provisional card).
        let live = f.held && f.state == .running && !f.void && !f.senderLeft
        if f.senderLeft {
            if sender.request != nil { fail("senderLeavesNoEffects", "S's reminder stays after S left the chat") }
            if sender.card != nil { fail("senderLeavesNoEffects", "S's card stays after S left the chat") }
        }
        if let r = sender.request {
            if !live { fail("senderReminderOnlyWhileWanted", "S's reminder is pending for a countdown not running") }
            if n < f.end, r.fire != f.end { fail("senderReminderAtTheEnd", "S's reminder fires at \(r.fire), the end is \(f.end)") }
            if n < f.end, r.names != names { fail("senderNamesCurrent", "S's reminder names \(r.names), R is \(names)") }
        } else if live, sender.rem == .none, f.end - n >= cfg.minLeadReminder {
            fail("senderReminderWhileWanted", "S's countdown runs and S has no reminder")
        }
        if sender.card == nil, knowsAccepted, live, sender.app == .foreground, n < f.end, f.end - n >= cfg.minLeadCard {
            fail("senderCardWhileStartable", "S's accepted countdown runs with time left and S has no card")
        }
        if server.failed, sender.card != nil { fail("provisionalCardEnds", "S's card stays after the send failed") }
        if let c = sender.card {
            if c.provisional {
                if knowsAccepted { fail("provisionalCardEnds", "S's card is still provisional after the accept") }
                if n >= c.e { fail("provisionalCardEnds", "S's provisional card outlived its provisional end") }
            } else {
                if !live || n >= f.end + cfg.settleAfter { fail("senderCardOnlyWhileKept", "S's card stays for a countdown not kept") }
                if c.e != f.end { fail("senderCardFollowsFold", "S's card ends at \(c.e), the fold says \(f.end)") }
                if c.faces != names { fail("senderCardFollowsFold", "S's card shows \(c.faces), R is \(names)") }
            }
        }
        return out
    }

    /// Only the clock conversion reads the wall clock: with the wall clock moved and every
    /// wall-derived value moved with it (the record's offset, the cards' stale dates), the queue's
    /// next work is the same, except the stamp a local card start takes from it (§13.4 Stamps).
    func wallClockFailures(_ cfg: Config) -> [Failure] {
        var out: [Failure] = []
        for p in phones.indices {
            var other = self
            other.phones[p].wallOffset += 3
            // Without a sample Plain derives nothing from the wall clock: nothing to move with it.
            if now(p) != nil { other.phones[p].record?.offset -= 3 }
            for i in other.phones[p].cards.indices where now(p) != nil {
                other.phones[p].cards[i].staleWall += 3
                if other.phones[p].cards[i].drawn.rev >= 0 { other.phones[p].cards[i].drawn.offset -= 3 }
            }
            func normal(_ w: Work?) -> Work? {
                if case .begin(.cardStart(let id, _), let rule) = w { return .begin(.cardStart(id: id, w: 0), rule) }
                return w
            }
            if normal(queueWork(p, cfg)) != normal(other.queueWork(p, cfg)) {
                out.append(Failure(property: "nothingReadsTheWallClock", phone: p, detail: "the queue's next work changed with the wall clock"))
            }
        }
        return out
    }

    // MARK: Eventual

    /// Every push, read, dispatch, extension and queue step that can run, run to the end, with
    /// time stopped: what each phone converges to.
    func completed(_ cfg: Config, pushes: Bool = true) -> (World, Bool) {
        let (w, finished, _) = completedWithTail(cfg, pushes: pushes)
        return (w, finished)
    }

    /// `completed`, with the last events it ran (to show a livelock's cycle).
    func completedWithTail(_ cfg: Config, pushes: Bool = true) -> (World, Bool, [Ev]) {
        var w = self
        var all = cfg
        all.families = Set(Family.allCases)
        all.senderEvents = []
        all.memberEvents = []
        all.budget = Budget(taps: 0, senderChanges: 0, crashes: 0, reboots: 0, samples: 99, wallJumps: 0, hides: 0,
                            signOuts: 0, blocks: 0, mutes: 0, swipes: 0, drops: 0, refusals: 0, nse: 99,
                            failures: 0, membership: 0, suspends: 0, auth: 0)
        var cov = Coverage()
        // iOS fires a due request at its moment, before any process can start.
        for p in w.phones.indices {
            if let r = w.phones[p].request, w.server.now >= r.fire { w.apply(.fire(p), all, &cov) }
        }
        if cfg.senderPhone, let r = w.sender.request, w.server.now >= r.fire { w.apply(.sFire, all, &cov) }
        for p in w.phones.indices {
            if !w.phones[p].unlocked { w.apply(.unlock(p), all, &cov) }
            if w.phones[p].app != .foreground { w.apply(.launch(p), all, &cov) }
            if !w.phones[p].sampled { w.apply(.sample(p, 0), all, &cov) }
        }
        if cfg.senderPhone, w.sender.app == .dead { w.apply(.sLaunch, all, &cov) }
        var tail: [Ev] = []
        for _ in 0..<600 {
            let evs = w.enabled(all)
            // The completion's order: fires, removals iOS applies, extensions, the fast path and the
            // taps that waited, the queue, pushes, reads, a send and the server taking it.
            func rank(_ e: Ev) -> Int? {
                switch e {
                case .fire, .sFire: 0
                case .nApply, .aApply, .nseApply: 1
                case .nseStep, .nseDeadline: 2
                case .fastStep, .fastDeadline, .takeTap: 3
                case .appStep, .sStep: 4
                case .deliverStart: pushes ? 5 : nil
                case .deliverContent: pushes ? 6 : nil
                case .readStart, .queueRead, .sRead: 7
                case .dispatch, .serverTake(_, true, false): 8
                default: nil
                }
            }
            var pick: Ev?
            var best = Int.max
            for e in evs { if let r = rank(e), r < best { best = r; pick = e } }
            guard let e = pick else { return (w, true, tail) }
            w.apply(e, all, &cov)
            tail.append(e)
            if tail.count > 12 { tail.removeFirst() }
        }
        return (w, false, tail)
    }


    // MARK: The answer oracle (§13.2), from history only

    /// The oracle's own replay of the server's log over a set of stored events, written apart from
    /// `foldEvents` on purpose: the countdown's state and end, R's membership, and the answers the
    /// server counted (each before the end, while running, R a member, above no Delete Conversation).
    struct Replay {
        var held = false
        var running = false
        var gone = false
        var end = 0
        var member = true
        var deleted = false
        var answer: (v: Ans, phone: Int, at: Int, lc: Int)?
        var counted = Set<Int>()
        /// Round 11: the account's settings these stored events give (the latest of each).
        var blocked = false
        var hidden = false
        var muted = false
    }

    func replay(_ mask: UInt64, _ cfg: Config) -> Replay {
        var r = Replay()
        for i in server.log.indices where mask & (1 << UInt64(i)) != 0 {
            switch server.log[i].kind {
            case .block: r.blocked = true
            case .unblock: r.blocked = false
            case .hide: r.hidden = true
            case .unhide: r.hidden = false
            case .mute: r.muted = true
            default: break
            }
        }
        guard mask & 1 != 0 else {
            // Leaving a chat is a conversation-level fact known even when the countdown is not held
            // (lead ruling 2026-12-13); keep every other replay field default.
            for i in server.log.indices.dropFirst() where mask & (1 << UInt64(i)) != 0 {
                switch server.log[i].kind {
                case .leave: r.member = false
                case .rejoin: r.member = true
                default: break
                }
            }
            return r
        }
        r.held = true
        r.running = true
        r.end = server.log[0].at + cfg.duration
        var ext = 0
        for i in server.log.indices.dropFirst() where mask & (1 << UInt64(i)) != 0 {
            let e = server.log[i]
            switch e.kind {
            case .countdown, .senderLeave, .senderRejoin, .block, .unblock, .hide, .unhide, .mute: break
            case .extend:
                if r.running, e.at < r.end, ext < cfg.maxExtensions { r.end += cfg.extendBy; ext += 1 }
            case .cancel, .replace:
                if r.running, e.at < r.end { r.running = false }
            case .unsend:
                r.running = false
                r.gone = true
            case .leave: r.member = false
            case .rejoin: r.member = true
            case .deleteThrough: r.deleted = true; r.gone = true
            case .answer(let v, let ph, let lc):
                if r.running, e.at < r.end, r.member, !r.deleted {
                    r.answer = (v, ph, e.at, lc)
                    r.counted.insert(i)
                }
            }
        }
        return r
    }

    /// `Answerable` (§13.6), recomputed from the facts a drain or promotion read.
    func answerableFrom(_ j: Judge, _ cfg: Config) -> Bool {
        let r = replay(j.stored, cfg)
        return j.signedIn && r.held && r.running && !r.blocked && r.member && !r.deleted && !cfg.voidCountdown && !j.gap
    }

    /// Round 12: a tap drained as an unread action (§13.2): unread at intake (the ghost written
    /// then) and its countdown still not held in the events its drain read.
    func unreadWhenDrained(_ m: TapRecord, _ j: Judge) -> Bool { m.unreadAtTap && j.stored & 1 == 0 }

    enum Fate: Equatable { case waiting, unread, notMade, made(postEnd: Bool) }

    /// What a tap became (§13.2, §13.7), from what was read when it was judged: nothing (not an
    /// answer when judged, or a moment at or after the end), an answer action, or a plain reaction
    /// after the end. `waiting`: still in the journal; `unread`: drained before its countdown was
    /// held, not promoted yet (an action that counts at once for the selection).
    func fate(_ m: TapRecord, _ cfg: Config) -> Fate {
        guard let j = m.drained else { return .waiting }
        guard j.signedIn, !m.lostAtSignOut else { return .notMade }
        if unreadWhenDrained(m, j) {
            guard let pj = m.promoted else { return .unread }
            return answerableFrom(pj, cfg) ? .made(postEnd: false) : .notMade
        }
        let r = replay(j.stored, cfg)
        if m.value == .none, r.held, r.running, let mo = m.moment, mo >= r.end { return .made(postEnd: true) }
        guard answerableFrom(j, cfg) else { return .notMade }
        if let mo = m.moment, mo >= r.end { return .notMade }
        return .made(postEnd: false)
    }

    func serverIndex(_ p: Int, _ lc: Int) -> Int? {
        server.log.firstIndex { if case .answer(_, let q, let l) = $0.kind { q == p && l == lc } else { false } }
    }

    /// The answer a phone shows now (§13.2, §13.7), from history and from what this phone has
    /// stored, in every state (not only after a reconnect): its newest tap still in the journal;
    /// else, on a cut countdown still running without a lift (G11), none; else the effective
    /// answer: its own latest action while it is pending (queued, unread, or sent with its copy not
    /// read yet), unless the server counted or refused it (then the latest answer the server
    /// counted, as stored here), or it was dropped or accepted after the end (then it stands only
    /// with a moment before the end, and no other phone's counted answer after that moment). Nil
    /// when no surface shows an answer: never accepted, void, unsent, under a Delete Conversation.
    func expectedSelection(_ p: Int, _ cfg: Config) -> Ans? { expectedAnswer(p, cfg)?.sel }

    /// The selection, the effective answer and whether it lifts the latest cut (G11), from history.
    func expectedAnswer(_ p: Int, _ cfg: Config) -> (sel: Ans, eff: Ans, lifted: Bool)? {
        guard server.accepted, !cfg.voidCountdown else { return nil }
        let ph = phones[p]
        let rep = replay(ph.stored, cfg)
        guard !rep.gone else { return nil }
        let taps = ph.tapLog.filter { $0.acct == .r }.sorted { $0.lc > $1.lc }
        let waiting = taps.first(where: { fate($0, cfg) == .waiting })
        let counted = rep.answer
        var eff: (v: Ans, ownLc: Int?) = (counted?.v ?? Ans.none, counted.flatMap { $0.phone == p ? $0.lc : nil })
        /// A late action (dropped, or accepted at or after the end): it stands only with a moment
        /// before the end and no other phone's counted answer after that moment.
        enum Late { case stands, skip, fold }
        func late(_ m: TapRecord) -> Late {
            guard let mo = m.moment, mo < rep.end else { return .skip }
            if let a = counted, a.phone != p, a.at > mo { return .fold }
            return .stands
        }
        scan: for m in taps {
            var postEnd = false
            switch fate(m, cfg) {
            case .waiting, .notMade: continue scan
            case .unread: eff = (m.value, m.lc); break scan
            case .made(let pe): postEnd = pe
            }
            if m.refusedBy(ph) { break scan }
            if let k = serverIndex(p, m.lc), ph.stored & (1 << UInt64(k)) != 0 {
                if rep.counted.contains(k) { break scan }
                if postEnd { continue scan }
                switch late(m) {
                case .stands: eff = (m.value, m.lc); break scan
                case .skip: continue scan
                case .fold: break scan
                }
            }
            // No copy stored here: pending, unless the outbox dropped it after the end as it read
            // the end at its send. Round 6: from the facts the outbox read, whether or not the
            // server took an earlier send of it (a copy this phone has not stored).
            var dropped = false
            if !postEnd, let n = m.dispatchNow {
                let r = replay(m.dispatchStored, cfg)
                dropped = r.held && n >= r.end
            }
            if !dropped {
                if postEnd { continue scan }
                eff = (m.value, m.lc)
                break scan
            }
            switch late(m) {
            case .stands: eff = (m.value, m.lc); break scan
            case .skip: continue scan
            case .fold: break scan
            }
        }
        // G11: a cut (a block, a leave) suppresses the answer while the countdown runs, until an
        // In or Late made here after the cut. Round 8: every cut counts from when it is learned
        // (`cutLcs` is written by the event that stores it), drained or not.
        var lifted = true
        var sel = eff.v
        if let cut = ph.cutLcs.max() {
            lifted = eff.v.isInOrLate && (eff.ownLc.map { $0 > cut } ?? false)
            let notEnded = rep.held && rep.running && (now(p).map { $0 < rep.end } ?? true)
            if !lifted && notEnded { sel = Ans.none }
        }
        // The newest tap not yet judged shows first (§13.7, "computed, never patched").
        if let waiting { sel = waiting.value }
        return (sel, eff.v, lifted)
    }

    /// The local stop (§13.7), from history: the latest Can't owns it from its tap, unless it
    /// answered nothing when judged (void, cancelled, not answerable: not merely late); a newer
    /// In or Late lifts it when drained as an answer or unread.
    func expectedStop(_ p: Int, _ cfg: Config) -> Bool { expectedStopLc(p, cfg) != nil }

    /// The lc of the Can't that holds the stop, from history (`expectedStop`).
    func expectedStopLc(_ p: Int, _ cfg: Config) -> Int? {
        var stop: Int?
        for m in phones[p].tapLog.filter({ $0.acct == .r }).sorted(by: { $0.lc < $1.lc }) {
            if m.value == .cant {
                stop = m.lc
                if let j = m.drained, j.signedIn, !m.lostAtSignOut {
                    if unreadWhenDrained(m, j) {
                        if let pj = m.promoted, !answerableFrom(pj, cfg) { stop = nil }
                    } else if !answerableFrom(j, cfg) {
                        stop = nil
                    }
                }
            } else if m.value.isInOrLate, let s = stop, m.lc > s, let j = m.drained, j.signedIn, !m.lostAtSignOut {
                if unreadWhenDrained(m, j) || fate(m, cfg) != .notMade { stop = nil }
            }
        }
        return stop
    }

    /// Round 12: the stop's moment, the server time Plain took the Can't (`TapRecord.takenAt`).
    func stopTakenAt(_ p: Int, _ lc: Int) -> Int {
        phones[p].tapLog.first(where: { $0.lc == lc })?.takenAt ?? 0
    }

    /// Round 12: why a ring of request `r` would be wrong now, from history and the ghosts only
    /// (never the reducer's stop, record, fold or predicates): the words of a hidden message, a
    /// stop (the Can't in the tap log), an NSE mark (the extension's durable file), a change
    /// that ends Wants (`historyWants`), an add made for an end before the one stored (a +5
    /// read: it would ring early), a second ring, the late grace past, or a record written
    /// consumed (`Trace.consumed`, written at the record's write). Nil: a ring would be right.
    /// `atFire`: judged on Plain's clock at the request's own fire moment (a crash asks whether
    /// the ring it leaves behind will be wrong), else now (the fire event).
    func ringWrong(_ p: Int, _ r: Request, _ cfg: Config, atFire: Bool = false) -> String? {
        let ph = phones[p]
        let rep = replay(ph.stored, cfg)
        let clock = atFire ? now(p).map { r.fire + ($0 - server.now) } : now(p)
        if !r.redacted && rep.hidden { return "rang with the words of a hidden message" }
        if expectedStop(p, cfg) || ph.nseMark || (rep.held && historyWants(p, cfg) != true) {
            return "rang after a stop, an NSE mark, or a change this phone had processed"
        }
        if rep.held, r.end < rep.end, clock.map({ $0 < rep.end }) ?? true {
            return "rang before the end this phone had stored (a +5 it had read)"
        }
        if ph.rings >= 1 { return "rang twice" }
        if rep.held, let n = clock, n >= rep.end + cfg.grace { return "rang past the late grace" }
        if ph.trace.consumed { return "rang after the reminder was consumed (G8)" }
        return nil
    }

    /// `Wants` (§13.6) from history: answerable now, the shown answer In or Late and lifted, no stop.
    func historyWants(_ p: Int, _ cfg: Config) -> Bool? {
        guard let a = expectedAnswer(p, cfg) else { return nil }
        let ph = phones[p]
        let facts = Judge(stored: ph.stored, signedIn: ph.account == .r && !ph.signOutOpen, gap: ph.historyIncomplete)
        return answerableFrom(facts, cfg) && a.lifted && a.eff.isInOrLate && !expectedStop(p, cfg)
    }

    // MARK: Round 12: the effects' oracle, from history and the trace only

    /// `Armable` (§13.6) from history: Wants, notifications allowed, the lead time left on Plain's
    /// clock, and no consumed record that rests on a cause (`Trace.consumedWhy`). A record
    /// written consumed with no cause excuses nothing.
    func historyArmable(_ p: Int, _ cfg: Config) -> Bool {
        let ph = phones[p]
        guard historyWants(p, cfg) == true, ph.notifAuth, let n = now(p), ph.trace.consumedWhy == nil else { return false }
        let end = replay(ph.stored, cfg).end
        return n < end && end - n >= cfg.minLeadReminder
    }

    /// `CardKept` (§13.6) from history: answerable, the answer lifted and not Can't, no stop,
    /// asked (or a pushed card, not muted), before settle, and not gone for this boot as observed
    /// at the event that took a seen card away (`Trace.goneBoot`).
    func historyKept(_ p: Int, pushed: Bool, _ cfg: Config) -> Bool {
        guard let a = expectedAnswer(p, cfg) else { return false }
        let ph = phones[p]
        let rep = replay(ph.stored, cfg)
        let facts = Judge(stored: ph.stored, signedIn: ph.account == .r && !ph.signOutOpen, gap: ph.historyIncomplete)
        let beforeSettle = now(p).map { $0 < rep.end + cfg.settleAfter } ?? true
        return answerableFrom(facts, cfg) && a.lifted && a.eff != .cant && !expectedStop(p, cfg)
            && (a.eff.isInOrLate || (pushed && !rep.muted)) && beforeSettle && ph.trace.goneBoot != ph.boot
    }

    /// `CardStartable` (§13.6) from history: a local card kept, the lead time left, Plain in the
    /// foreground with Live Activities allowed, no refused start since the last launch to the
    /// foreground (`Trace.startRefused`), and no card of the countdown live.
    func historyStartable(_ p: Int, _ cfg: Config) -> Bool {
        let ph = phones[p]
        guard historyKept(p, pushed: false, cfg), let n = now(p) else { return false }
        let end = replay(ph.stored, cfg).end
        return n < end && end - n >= cfg.minLeadCard && ph.app == .foreground && ph.laAuth
            && !ph.trace.startRefused && cardsOfR(p).isEmpty && ph.cards.count < 2
    }

    /// Why the reminder may be recorded consumed now (§13.3 step 1, G8, R1b, R34), from facts
    /// written at events: iOS fired or dropped it, the NSE's mark (a durable file the NSE wrote),
    /// a Can't's first removal whose record died (R1b), the fire moment Plain asked iOS for is
    /// past (`remFire`, written at the add's intent, its call, and the read-back of a request iOS
    /// holds: a value of Plain's own calls, never a judgement), or the late grace on Plain's clock.
    /// `resolving`: the record being replaced; a write that resolves a removal's intent may also
    /// rest on the cause the facts gave at that intent (`Trace.intentCause`).
    func consumeCause(_ p: Int, _ cfg: Config, resolving old: Rem? = nil) -> ConsumeCause? {
        if case .removing? = old, let c = phones[p].trace.intentCause { return consumeCause(p, cfg) ?? c }
        let ph = phones[p]
        if ph.trace.fired { return .fired }
        if ph.trace.requestDropped { return .dropped }
        if ph.nseMark { return .nseMark }
        if ph.trace.unrecordedRemoval { return .unrecordedRemoval }
        guard let n = now(p) else { return nil }
        if ph.remFire > 0, ph.remFire <= server.now { return .pastFire }
        let rep = replay(ph.stored, cfg)
        // §13.3 step 4: a ring that can no longer come within the late grace (its next moment,
        // on Plain's clock, is at or past it) is removed and consumed.
        if rep.held, n + 1 >= rep.end + cfg.grace { return .pastGrace }
        return nil
    }

    /// Every action this phone made that the server did not refuse reaches the server's log once,
    /// unless the outbox dropped it after the end as it read it then (§13.2, M).
    func owedFailures(_ p: Int, _ cfg: Config) -> [Failure] {
        var out: [Failure] = []
        let ph = phones[p]
        for m in ph.tapLog where m.acct == .r && !m.refusedBy(ph) {
            guard case .made(let postEnd) = fate(m, cfg) else { continue }
            if serverIndex(p, m.lc) != nil { continue }
            if !postEnd, let n = m.dispatchNow {
                let r = replay(m.dispatchStored, cfg)
                if r.held, n >= r.end { continue }
            }
            out.append(Failure(property: "answerReachesFriends", phone: p,
                               detail: "action \(m.lc) (\(m.value)) was an answer and never reached the server"))
        }
        return out
    }

    func eventualFailures(_ cfg: Config) -> [Failure] {
        let (w, finished, tail) = completedWithTail(cfg)
        var out: [Failure] = []
        guard finished else {
            return [Failure(property: "progress", phone: 0,
                            detail: "the phones never settle (a livelock); last events: " + tail.map(\.description).joined(separator: " | "))]
        }
        out += w.alwaysFailures(cfg)
        // Every tap is taken, unless its process was killed while it waited (round 6).
        for p in w.phones.indices {
            let ph = w.phones[p]
            for a in ph.arrivals where !ph.taken.contains(a.lc) && !ph.lostTaps.contains(a.lc) {
                out.append(Failure(property: "everyTapTaken", phone: p, detail: "tap \(a.lc) (\(a.value)) was never taken"))
            }
            if !w.server.wire.isEmpty { out.append(Failure(property: "progress", phone: p, detail: "a request is still on the wire")) }
        }
        for p in w.phones.indices where !w.phones[p].signOutOpen {
            if !w.quiescent(p, cfg) { out.append(Failure(property: "progress", phone: p, detail: "not quiescent after completion")) }
            out += w.quiescentFailures(p, cfg)
        }
        for p in w.phones.indices {
            let ph = w.phones[p]
            // Round 11: every obligation has its event. A sign-out finishes (§13.3 Sign-out).
            if ph.signOutOpen { out.append(Failure(property: "signOutFinishes", phone: p, detail: "the sign-out never finished")) }
            // An unmatched pushed card goes once Plain runs signed in and online (§13.4 row 8).
            // Round 12: whether or not S's send was accepted.
            if ph.account == .r {
                let held = w.replay(ph.stored, cfg).held
                for c in ph.cards where c.pushed && c.a == .r && (c.stray || !held) {
                    out.append(Failure(property: "unmatchedCardEnds", phone: p, detail: "card \(c.id) of a countdown not held stays live"))
                }
            }
        }
        out += w.senderQuiescentFailures(cfg)
        let rPhones = w.phones.indices.filter { w.phones[$0].account == .r && !w.phones[$0].signOutOpen }
        // Round 12: the log the recipients can read (none of it before S's send is accepted).
        let serverFold = foldEvents(w.server.log, stored: w.visibleLog(), cfg)
        // The server's own row (L7, L8): what the channel publishes; equal to the fold unless the
        // sender's client is modified.
        let row = w.server.row(cfg)
        for p in rPhones {
            let f = w.fold(p, cfg)
            if f.end != serverFold.end || f.state != serverFold.state {
                out.append(Failure(property: "phonesConverge", phone: p, detail: "fold \(f.state) \(f.end), server \(serverFold.state) \(serverFold.end)"))
            }
            // Stated (C14 f failing): a late start that missed newer content keeps its start content.
            for c in w.cardsOfR(p) where c.pushed && f.held && !c.missedContent {
                if c.content.e != row.end {
                    out.append(Failure(property: "phonesConverge", phone: p, detail: "pushed card shows \(c.content.e), the server's end is \(row.end)"))
                }
            }
            // The answer each phone shows is the one its history gives (not merely the same on
            // both), cuts, lifts and frozen answers included.
            if let want = w.expectedSelection(p, cfg), w.selection(p, cfg).0 != want {
                out.append(Failure(property: "answerCorrect", phone: p, detail: "shows \(w.selection(p, cfg).0), the history says \(want)"))
            }
            // Effects follow the history too, not only the reducer's own predicates.
            if let wants = w.historyWants(p, cfg), !wants {
                if w.phones[p].request != nil {
                    out.append(Failure(property: "reminderMatchesHistory", phone: p, detail: "a reminder is pending while the history says no reminder is wanted"))
                }
                for c in w.cardsOfR(p) where !c.pushed {
                    out.append(Failure(property: "cardMatchesHistory", phone: p, detail: "local card \(c.id) is live while the history says it is not wanted"))
                }
            }
            out += w.owedFailures(p, cfg)
        }
        // S, an observer of R's answer: once it read everything, it shows the counted answer.
        if cfg.senderPhone, w.server.accepted, w.sender.stored == (1 << UInt64(w.server.log.count)) - 1 {
            let want = w.replay((1 << UInt64(w.server.log.count)) - 1, cfg).answer?.v ?? .none
            if w.senderFold(cfg).answer != want {
                out.append(Failure(property: "answerCorrect", phone: 9, detail: "S sees \(w.senderFold(cfg).answer), the server counted \(want)"))
            }
        }
        return out
    }
}
