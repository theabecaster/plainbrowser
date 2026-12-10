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
            if ph.rings - ph.orphanRings - ph.lateRemovalRings > 1 || ph.addedAfterRing {
                out.append(Failure(property: "ringsAtMostOnce", phone: p,
                                   detail: "rings \(ph.rings), added after a ring: \(ph.addedAfterRing) (G8)"))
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
            if mine.filter(\.pushed).count > 1 || mine.count > 2 {
                out.append(Failure(property: "atMostOneCardPerCountdown", phone: p, detail: "\(mine.count) cards live"))
            }
            // The tap's answer reaches every card live at the tap once the lock is free and the
            // fast path ran (after a crash: once the next process's first pass ran).
            if runs(p), !ph.fastRedraw, ph.fastOp == nil, ph.lock == nil, ph.record != nil {
                for c in mine where ph.tapCards.contains(c.id) && c.drawn.rev < ph.tapRev && !ph.redrawPending.contains(c.id) {
                    out.append(Failure(property: "tapDrawnAtOnce", phone: p,
                                       detail: "card \(c.id) draws revision \(c.drawn.rev), the tap wrote \(ph.tapRev)"))
                }
            }
            // A stop acts at once: once its intents are closed no request is pending, except one an
            // add in flight is about to remove at its second mark check (§13.3), one whose removal
            // died with its process (R1, `orphaned`), or one a running Plain removes next (instant).
            if ph.stopLc != nil, !ph.stopRemoveOpen, ph.request != nil, !ph.orphaned, !ph.removalInFlight, !runs(p) {
                var addInFlight = false
                if case .remAdd = ph.op?.kind { addInFlight = true }
                if case .remAdd = ph.fastOp?.kind { addInFlight = true }
                if case .arming = ph.rem { addInFlight = true }
                if !addInFlight {
                    out.append(Failure(property: "stopActsAtOnce", phone: p, detail: "a request is pending under a closed stop"))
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
            if ph.hidden, !ph.hideResidual {
                let redrawing = runs(p) && (ph.fastRedraw || ph.fastOp != nil || ph.lock != nil || !ph.redrawPending.isEmpty
                                            || queueWork(p, cfg) != nil || ph.op != nil)
                for c in mine where c.drawn.words == .full && !redrawing {
                    out.append(Failure(property: "hiddenWordsNeverShown", phone: p, detail: "card \(c.id) draws the words of a hidden message"))
                }
            }
        }
        // Only a countdown-wide fact ends the shared channel (§13.5): never R's leave or Delete
        // Conversation.
        if let last = server.contents.last, last.end {
            let all: UInt64 = (1 << UInt64(server.log.count)) - 1
            let f = foldEvents(server.log, stored: all, cfg)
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
        return runs(p) && ph.sampled && !ph.signOutOpen && !ph.removalInFlight
            && ph.op == nil && ph.fastOp == nil && !ph.fastRedraw && ph.lock == nil && !ph.nseWaiting
            && !stopWork(p) && ph.journal.isEmpty && queueWork(p, cfg) == nil
    }

    func quiescentFailures(_ p: Int, _ cfg: Config) -> [Failure] {
        var out: [Failure] = []
        func fail(_ name: String, _ d: String) { out.append(Failure(property: name, phone: p, detail: d)) }
        let ph = phones[p]
        // Cards of another account than the one signed in never stay (any account).
        for c in ph.cards where c.a != ph.account { fail("cardOnlyForSignedInAccount", "card \(c.id) belongs to \(c.a), signed in as \(ph.account)") }
        guard ph.account == .r else {
            // Signed out, or another account: nothing of R's is left.
            if ph.request != nil { fail("signedOutClean", "R's reminder is pending") }
            if ph.deliveredRow != nil { fail("signedOutClean", "R's delivered reminder is shown") }
            if ph.record != nil { fail("signedOutClean", "R's App Group record is left") }
            return out
        }
        let f = fold(p, cfg)
        guard let n = now(p) else { return out }
        // The reminder equals the predicates.
        if let r = ph.request {
            if !wants(p, cfg) { fail("reminderOnlyWhileWanted", "a request is pending while Wants fails (cancelled, Can't, stop, cut, signed out)") }
            if ph.nseMark { fail("reminderOnlyWhileWanted", "a request is pending under an NSE mark") }
            if ph.hidden && !r.redacted { fail("hiddenWordsNeverShown", "an unredacted request is pending for a hidden message") }
            if n >= f.end + cfg.grace { fail("endedShowsEnded", "a request is pending past the late grace") }
            if ph.rem != .armed { fail("recordsMatchSystem", "a pending request is recorded \(ph.rem)") }
            if n < f.end, let fv = fireView(p), fv != f.end, !due(p) {
                fail("reminderAtTheEnd", "the request fires at \(fv), the end is \(f.end)")
            }
        } else if armable(p, cfg) && !ph.nseMark {
            fail("reminderWhileWanted", "Armable holds and no request is pending")
        }
        // A newer local In or Late always lifts an older stop (§13.7), read or not.
        if let s = ph.stopLc, ph.actions.contains(where: { $0.lc > s && $0.value.isInOrLate && $0.sent != .ignored }) {
            fail("stopLiftedByNewerIn", "an In or Late after the stop (lc \(s)) left the stop in place")
        }
        // A void countdown answers nothing and starts nothing (§13.2, §13.6).
        if f.held, f.void {
            if ph.actions.contains(where: { if case .sent = $0.sent { true } else { false } }) { fail("voidAnswersNothing", "an answer to a void countdown was sent") }
            if ph.request != nil { fail("voidAnswersNothing", "a reminder for a void countdown") }
            if cardsOfR(p).contains(where: { !$0.pushed }) { fail("voidAnswersNothing", "a local card for a void countdown") }
            if ph.stopMark { fail("voidAnswersNothing", "a stop from an unread Can't on a void countdown was kept") }
        }
        // The delivered row (§13.3 "Delivered rows"): only while Wants holds, before settle, at
        // the end it fired for, until the chat is opened, and never with the words of a hidden message.
        if let row = ph.deliveredRow {
            if ph.chatOpened { fail("deliveredRowOnlyWhileWanted", "a delivered reminder stays after the chat was opened") }
            if ph.hidden && row == .full { fail("hiddenWordsNeverShown", "a delivered reminder shows the words of a hidden message") }
            if !wants(p, cfg) { fail("deliveredRowOnlyWhileWanted", "a delivered reminder stays after Wants failed") }
            if n >= f.end + cfg.settleAfter { fail("deliveredRowOnlyWhileWanted", "a delivered reminder stays after settle") }
            if f.end > ph.deliveredEnd { fail("deliveredRowOnlyWhileWanted", "a delivered \"Now\" stays after a late extension") }
        }
        // Cards equal the predicates.
        let mine = cardsOfR(p)
        if mine.count > 1 { fail("atMostOneCardPerCountdown", "\(mine.count) cards live after the pass") }
        for c in mine {
            if f.held && !cardKept(p, pushed: c.pushed, cfg) { fail("cardOnlyWhileKept", "card \(c.id) is live while CardKept fails") }
            if !f.held && !c.pushed { fail("cardOnlyWhileKept", "a local card for a countdown not held") }
            if !c.pushed {
                if !ph.verified.contains(c.id) { fail("localCardVerified", "card \(c.id) is not verified") }
                if c.content.e != f.end || c.content.z != (n >= f.end) {
                    fail("localCardFollowsFold", "card \(c.id) shows e \(c.content.e) z \(c.content.z), the fold says \(f.end)")
                }
            }
            // The stale date and the view's offset follow Plain's clock (a hand-set clock, a sample).
            if !c.content.z, let s = staleWallFor(p, c.content.e), s != c.staleWall {
                fail("staleDateFollowsClock", "card \(c.id) turns stale at wall \(c.staleWall), the end is at wall \(s)")
            }
        }
        if cardStartable(p, cfg) { fail("cardWhileStartable", "CardStartable holds and no card started") }
        // What the cards draw equals the record, and the record equals the selection.
        if f.held, !mine.isEmpty {
            if !recordMatches(p, cfg) { fail("recordFollowsFacts", "the App Group record is stale") }
            for c in mine where c.drawn != render(p) {
                fail("cardDrawsRecord", "card \(c.id) draws \(c.drawn), the record is \(String(describing: ph.record))")
            }
        }
        if ph.hidden {
            for c in mine where c.drawn.words == .full { fail("hiddenWordsNeverShown", "card \(c.id) shows words for a hidden message") }
        }
        if !running(p, cfg) {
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
        let names: Ans = f.answer.isInOrLate ? f.answer : .none
        let live = f.held && f.state == .running && !f.void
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
            // The completion's order: fires, removals iOS applies, extensions, the fast path, the
            // queue, pushes, reads, an accepted dispatch.
            func rank(_ e: Ev) -> Int? {
                switch e {
                case .fire, .sFire: 0
                case .removalApplied: 1
                case .nseStep, .nseDeadline: 2
                case .fastStep, .fastDeadline: 3
                case .appStep, .sStep: 4
                case .deliverStart: pushes ? 5 : nil
                case .deliverContent: pushes ? 6 : nil
                case .queueRead, .sRead: 7
                case .dispatch(_, true): 8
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

    /// The answer oracle (§13.2), from the history rather than from the phone's derived state:
    /// the server's own record of R's answers, and each phone's own taps. Nil when the answer is
    /// moot (never accepted, void, cancelled, replaced, unsent, deleted). The rule: the latest
    /// answer the server counted before the end, except that a phone whose own latest tap was
    /// made before the end (by its clock) and after that answer, but did not count, shows its tap.
    struct Truth { var end: Int; var answer: (v: Ans, phone: Int, at: Int)?; var counted: Set<Int> }

    /// The server's record of R's answer, replayed from the log on its own (not the fold).
    func oracleTruth(_ cfg: Config) -> Truth? {
        guard server.accepted, !cfg.voidCountdown else { return nil }
        var end = server.log[0].at + cfg.duration
        var ext = 0
        var member = true
        var truth: (v: Ans, phone: Int, at: Int)?
        var counted = Set<Int>()
        for i in 1..<server.log.count {
            let e = server.log[i]
            switch e.kind {
            case .countdown: break
            case .extend:
                if e.at < end, ext < cfg.maxExtensions { end += cfg.extendBy; ext += 1 }
            case .cancel, .replace:
                if e.at < end { return nil }
            case .unsend, .deleteThrough:
                return nil
            case .leave: member = false
            case .rejoin: member = true
            case .answer(let v, let ph, _):
                if e.at < end, member { truth = (v, ph, e.at); counted.insert(i) }
            }
        }
        return Truth(end: end, answer: truth, counted: counted)
    }

    /// The answers this phone may show (§13.2), from history only: the server's log, replayed on
    /// its own, and the phone's own taps as the events recorded them (value, server time, the
    /// account signed in, the sender blocked, the history known incomplete), never the reducer's
    /// actions, outcomes or decisions. Nil when the answer is moot (never accepted, void,
    /// cancelled, replaced, unsent, deleted). Rule: this phone's latest answer tap, if it was an
    /// answer when made (signed in as R, the countdown running at that server time, R a member,
    /// the sender not blocked, history complete) and made before the end, the server did not
    /// refuse it, and no later answer from the other phone counted; else the latest answer the
    /// server counted. Within one tick of the end (the sample error) either is allowed.
    func expectedAnswers(_ p: Int, _ cfg: Config) -> Set<Ans>? {
        guard let t = oracleTruth(cfg) else { return nil }
        // Moot on this phone: the sender blocked, the history incomplete, or R left the chat
        // (G11 cuts the countdown; covered by `cardOnlyWhileKept` and the reminder properties).
        let ph = phones[p]
        if ph.blockedEver || ph.historyIncomplete { return nil }
        if server.log.contains(where: { $0.kind == .leave }) { return nil }
        let counted = t.answer?.v ?? .none
        // The end as it stood before a tap (a +5 sent after the tap does not move it), and
        // whether a +5 landed at the same server time (order unknown here: either is allowed).
        func endBefore(_ at: Int) -> (end: Int, tie: Bool) {
            var end = server.log[0].at + cfg.duration
            var ext = 0
            var tie = false
            for e in server.log.dropFirst() where e.kind == .extend {
                if e.at == at { tie = true }
                if e.at < at, e.at < end, ext < cfg.maxExtensions { end += cfg.extendBy; ext += 1 }
            }
            return (end, tie)
        }
        func serverIndex(_ m: TapRecord) -> Int? {
            server.log.firstIndex { if case .answer(_, let q, let lc) = $0.kind { q == p && lc == m.lc } else { false } }
        }
        // This phone's latest tap that could change its answer: made signed in as R and either
        // counted by the server, or made before the end by its own moment (no sample, no moment:
        // it counts only through the server, G2). A plain reaction before the end replaces an
        // answer. Taps near the end (the sample error) or tied with a +5 allow either answer.
        let mine = ph.tapLog.filter { $0.acct == .r }.sorted { $0.lc > $1.lc }
        var nearEnd: [Ans] = []
        var chosen: TapRecord?
        for m in mine {
            if m.refusedBy(ph) { continue }
            if let i = serverIndex(m), t.counted.contains(i) { chosen = m; break }
            guard let mo = m.moment else { continue }
            let (e, tie) = endBefore(m.at)
            if tie || (mo >= e - 2 && mo <= e + 2) { nearEnd.append(m.value) }  // the sample error is at most 2
            if mo < e { chosen = m; break }
        }
        guard let tap = chosen else { return Set([counted] + nearEnd) }
        if let i = serverIndex(tap), t.counted.contains(i) { return Set([counted] + nearEnd) }
        // Made before the end, never counted (dropped or accepted late): this phone only, unless
        // the other phone's answer counted after it (§13.2).
        if let a = t.answer, a.phone != p, a.at > tap.at { return Set([counted] + nearEnd) }
        if let a = t.answer, a.phone != p, a.at == tap.at { return Set([counted, tap.value] + nearEnd) }
        // A sign-out after the tap: drained before it, the tap waits in the outbox for the next
        // sign-in; still in the journal, it answers nothing (§13.3, Sign-out).
        if tap.signOutAfter { return Set([counted, tap.value] + nearEnd) }
        return nearEnd.isEmpty ? [tap.value] : Set([counted, tap.value] + nearEnd)
    }

    func eventualFailures(_ cfg: Config) -> [Failure] {
        let (w, finished, tail) = completedWithTail(cfg)
        var out: [Failure] = []
        guard finished else {
            return [Failure(property: "progress", phone: 0,
                            detail: "the phones never settle (a livelock); last events: " + tail.map(\.description).joined(separator: " | "))]
        }
        out += w.alwaysFailures(cfg)
        for p in w.phones.indices where !w.phones[p].signOutOpen {
            if !w.quiescent(p, cfg) { out.append(Failure(property: "progress", phone: p, detail: "not quiescent after completion")) }
            out += w.quiescentFailures(p, cfg)
        }
        out += w.senderQuiescentFailures(cfg)
        let rPhones = w.phones.indices.filter { w.phones[$0].account == .r && !w.phones[$0].signOutOpen }
        let serverFold = foldEvents(w.server.log, stored: (1 << UInt64(w.server.log.count)) - 1, cfg)
        for p in rPhones where w.server.accepted {
            let f = w.fold(p, cfg)
            if f.end != serverFold.end || f.state != serverFold.state {
                out.append(Failure(property: "phonesConverge", phone: p, detail: "fold \(f.state) \(f.end), server \(serverFold.state) \(serverFold.end)"))
            }
            // Stated (C14 f failing): a late start that missed newer content keeps its start content.
            for c in w.cardsOfR(p) where c.pushed && f.held && !c.missedContent {
                if c.content.e != serverFold.end {
                    out.append(Failure(property: "phonesConverge", phone: p, detail: "pushed card shows \(c.content.e), the end is \(serverFold.end)"))
                }
            }
            // The answer each phone shows is the right one (not merely the same on both).
            if let want = w.expectedAnswers(p, cfg), !want.contains(w.effective(p, cfg).0) {
                out.append(Failure(property: "answerCorrect", phone: p, detail: "shows \(w.effective(p, cfg).0), the history says \(want)"))
            }
        }
        // S, an observer of R's answer: once it read everything, it shows the counted answer.
        if cfg.senderPhone, w.sender.stored == (1 << UInt64(w.server.log.count)) - 1, let t = w.oracleTruth(cfg) {
            let want = t.answer?.v ?? .none
            if w.senderFold(cfg).answer != want {
                out.append(Failure(property: "answerCorrect", phone: 9, detail: "S sees \(w.senderFold(cfg).answer), the server counted \(want)"))
            }
        }
        return out
    }
}
