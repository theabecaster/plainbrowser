// The countdown's effects on one phone (§13.3, §13.4), decided in one place (round 10).
//
// `desired` says what the effects should be, from durable facts and the clock only: the reminder
// request (none, and why; or one at the end with the message's words), whether the delivered row
// may stay, the cards Plain ends (each with its table row), whether the App Group record is needed
// and whether a local card starts. `effectWork` compares it with what the system holds (the pending
// request, an add on its way, the delivered row, the live cards, the record, the open intents) and
// returns the next call. Every trigger runs this same diff: the serial queue's pass (launch,
// foreground, a drained entry, a tick, a read, crash recovery), the stop's fast path and its
// deadline, a person's action (Can't, Hide, sign-out, block, leave, Delete Conversation), the
// removals a running Plain makes at once after any event (§13.9: an NSE mark, a stored change),
// and an add's or a card start's second check. A trigger only chooses how far it reaches (`Scope`,
// `Reach`); whether a call may bypass the effect lock is a property of the call the diff chose
// (`AtOnce`), never a decision of the trigger.
//
// The reminder's record `rem` is written by exactly three functions: `recordIntent` (a call is
// issued), `recordResult` (its result) and `reconciled` (the read-back from iOS's lists).

/// How a removal of the reminder is recorded when it is read back (§13.3 step 1).
enum Readback: Hashable, Sendable {
    /// Consumed when it fired (a delivered row, a fire moment past, a fire during the call), else none.
    case fired
    /// Consumed whatever the read-back says: the late grace, an NSE mark, a reminder consumed or
    /// rung already.
    case consumed
    /// Consumed only if it rang (its row delivered), else none: a stored +5 made it early (round 9).
    case rang
}

/// Why no request may be pending, or why the pending one goes (§13.3 steps 1, 2, 4; §13.7; sign-out).
enum Removal: Hashable, Sendable {
    case notSignedIn, signOut, nseMark, stopMark, wantsEnded, notHeld, consumed, rang, pastGrace
    /// A due (or clockless) request with words while the message is hidden (§13.3 step 2).
    case hiddenDue
    /// Its words would show while the message is hidden: Hide acts at once (§13.9, R4).
    case words
    /// A stored +5 makes it ring before the end (round 6; round 9: inside the due window too).
    case early
    /// The removal half of a replace (§13.3 step 4, the late grace's next moment).
    case replace

    var readback: Readback {
        switch self {
        case .nseMark, .consumed, .rang, .pastGrace: .consumed
        case .early: .rang
        default: .fired
        }
    }

    /// The delivered row goes with the request.
    var row: Bool {
        switch self {
        case .notSignedIn, .consumed, .rang, .early, .words, .replace: false
        default: true
        }
    }

    var rule: String {
        switch self {
        case .notSignedIn: "signOut.lateAddRemoved"
        case .signOut: "signOut.remove"
        case .nseMark: "13.3.nseMarkRemoves"
        case .stopMark: "13.3.stopMarkRemoves"
        case .wantsEnded, .notHeld: "13.3#3"
        case .consumed: "13.3.consumedPendingRemoved"
        case .rang: "13.3.rangDuringAdd"
        case .pastGrace: "13.3.pastGrace"
        case .hiddenDue: "13.3.hiddenDueRemoved"
        case .words: "hide.atOnce"
        case .early: "13.3.obsoleteRemoved"
        case .replace: "13.3#2"
        }
    }

    /// The same check run right after an add's call (§13.3, "checks the mark again after the add
    /// returns"): its tag, by the rule that removes what the add made.
    var afterAddRule: String {
        switch self {
        case .nseMark: "13.3.nseMarkAfterAdd"
        case .stopMark: "13.3.stopMarkAfterAdd"
        case .rang, .consumed: "13.3.rangDuringAdd"
        case .early: "13.3.endMovedAfterAdd"
        default: "13.3.wantsEndedAfterAdd"
        }
    }
}

/// A removal Plain makes at once, without the effect lock (§13.9): the request (pending, or an
/// add on its way, which the removal follows in iOS's queue) and the delivered row.
struct AtOnce: Hashable, Sendable {
    var why: Removal
    var request: Bool
    var row: Bool
}

/// What the countdown's effects on a phone should be now (§13.3, §13.4).
struct Desired: Sendable {
    enum Request: Hashable, Sendable {
        /// None may be pending. `atOnce`: a running Plain removes a pending one without the lock.
        case none(Removal, atOnce: Bool)
        /// One, ringing at the end with these words; `late`: inside the late grace (at the next moment).
        case ring(redacted: Bool, late: Bool)
        /// No clock (G2): what is pending stays and nothing is added; its words still never show.
        case unknown(redacted: Bool)
    }
    struct CardEnd: Hashable, Sendable {
        var id: Int
        var rule: String
    }
    var request = Request.unknown(redacted: false)
    /// An add may be made when none is pending: Armable, the record none, no mark.
    var add = false
    /// The delivered row goes, by this rule (nil: it may stay).
    var rowGoes: String?
    /// The cards Plain ends, in the order its steps run (§13.4 step 3), each with its row.
    var ends: [CardEnd] = []
    /// The App Group record is needed (a card is live or starts), and a local card starts.
    var needRecord = false
    var start = false
}

/// What a trigger runs of the diff.
enum Scope: Sendable {
    /// The serial queue's pass: everything, in the order of §13.3 and §13.4.
    case pass
    /// What the queue runs before it drains its journal: the removals owed at once, a sign-out's
    /// and a stop's open intents (§13.3 Sign-out, §13.7).
    case first
    /// A stop's open intents only (its fast path; with `.owned`, its deadline).
    case stop
    /// The removals a running Plain owes at once, without the lock (§13.9).
    case atOnce
    /// A tap's or Hide's redraw (§13.7): a card that does not draw the record.
    case redraw
}

/// How far an at-once removal reaches.
enum Reach: Sendable {
    /// A request iOS holds (after any event; an add's second check).
    case pending
    /// Also an add on its way and a delivered row alone: a person's action that ends Wants, the
    /// stop's first step and its deadline.
    case owned
    /// Hide: words (a request with words, an add with words on its way, a row with words) as
    /// `owned`, the rest as `pending`.
    case hide
}

extension World {
    // MARK: Desired (from durable facts and the clock only)

    func desired(_ p: Int, _ cfg: Config, cards: Bool = true) -> Desired {
        let ph = phones[p]
        let f = fold(p, cfg)
        let n = now(p)
        let w = wants(p, cfg)
        var d = Desired()
        // The reminder (§13.3): none while a rule forbids it, else one at the end with the words.
        // In priority order: the marks and a Wants that ended on a held countdown first (a running
        // Plain removes for them at once), then consumed and rung (G8, at once too), then the
        // late grace, then a countdown no longer held (both left to the pass).
        var why: Removal?
        if ph.account != .r { why = .notSignedIn }
        else if ph.nseMark { why = .nseMark }
        else if ph.stopMark { why = .stopMark }
        else if !w && f.held { why = ph.signOutOpen ? .signOut : .wantsEnded }
        else if ph.rem == .consumed { why = .consumed }
        else if ph.deliveredRow != nil { why = .rang }
        else if let n, n >= f.end + cfg.grace { why = .pastGrace }
        else if !w { why = .notHeld }
        if let why {
            let atOnce: Bool = switch why {
            case .notSignedIn, .notHeld, .pastGrace: false
            default: true
            }
            d.request = .none(why, atOnce: atOnce)
        } else if let n {
            d.request = .ring(redacted: ph.hidden, late: n >= f.end)
        } else {
            d.request = .unknown(redacted: ph.hidden)
        }
        d.add = why == nil && ph.rem == .none && armable(p, cfg)
        // The delivered row (§13.3 "Delivered rows"): an account not signed in keeps none of R's;
        // for R it goes at Hide (its words), chat open, settle, a late extension, when Wants stops
        // holding, and when an action on it answered nothing (§13.7).
        if ph.deliveredRow != nil {
            if ph.account != .r { d.rowGoes = "signOut.rowRemoved" }
            else if ph.rowAnsweredNothing || (ph.hidden && ph.deliveredRow == .full) || ph.chatOpened
                        || !w || !beforeSettle(p, cfg) || f.end > ph.deliveredEnd {
                d.rowGoes = "13.3.rowRemoved"
            }
        }
        guard cards else { return d }
        // The cards (§13.4 step 3, in its order).
        for c in ph.cards where c.a != ph.account || ph.account != .r || (c.a == .r && !c.stray && ph.stopMark) {
            d.ends.append(.init(id: c.id, rule: "13.4#8a"))
        }
        // Row 8left (lead ruling 2026-12-13): a card (pushed or local, stray or not) for a
        // conversation the signed-in account has left ends at the first pass with no wait for a
        // read or check, winning over row 8's keep-until-read and over row 7.
        if ph.account == .r, !f.member {
            for c in ph.cards where c.a == .r {
                d.ends.append(.init(id: c.id, rule: "13.4#8left"))
            }
        }
        // Row 8: an unmatched pushed card is kept until a queue read that began after Plain first
        // saw it has reached the head (its start lc at least the card's `seenLc`); then it ends.
        for c in ph.cards where c.pushed && (c.stray || !f.held) && ph.fullReadLc >= (c.seenLc ?? Int.max) {
            d.ends.append(.init(id: c.id, rule: "13.4#8end"))
        }
        let mine = cardsOfR(p)
        let pushed = mine.filter(\.pushed).sorted { $0.id < $1.id }
        let local = mine.filter { !$0.pushed }
        // Row 3: a local card under a pushed one. Row 14: a second pushed card.
        if !pushed.isEmpty, let l = local.first { d.ends.append(.init(id: l.id, rule: "13.4#3")) }
        if pushed.count > 1 { d.ends.append(.init(id: pushed[1].id, rule: "13.4#14")) }
        // Row 7: CardKept fails (an unmatched pushed card is row 8's: the countdown not held).
        if f.held, !mine.isEmpty {
            let keptPushed = cardKept(p, pushed: true, cfg)
            let keptLocal = cardKept(p, pushed: false, cfg)
            for c in mine where !(c.pushed ? keptPushed : keptLocal) { d.ends.append(.init(id: c.id, rule: "13.4#7")) }
        }
        // Unverified local cards (§13.4 Stamps).
        for c in local where !ph.verified.contains(c.id) { d.ends.append(.init(id: c.id, rule: "13.4.unverifiedEnded")) }
        d.start = cardStartable(p, cfg)
        d.needRecord = f.held && (!mine.isEmpty || d.start)
        return d
    }

    // MARK: The diff: the next call

    func effectWork(_ p: Int, _ cfg: Config, _ scope: Scope = .pass, reach: Reach = .pending) -> Work? {
        let ph = phones[p]
        switch scope {
        case .atOnce:
            return owedAtOnce(p, cfg, reach: reach).map(Work.now)
        case .redraw:
            guard let c = cardsOfR(p).first(where: { $0.drawn != renderCard(p, staleWall: $0.staleWall) && !ph.redrawPending.contains($0.id) })
            else { return nil }
            let stamp = c.pushed ? c.stamp : c.content.w
            return .begin(.redraw(id: c.id, content: c.content, stamp: stamp, staleWall: c.staleWall, wall: ph.wallOffset), "13.7.tapRedraw")
        case .stop:
            return stopStep(p, reach: reach)
        case .first, .pass:
            if let a = owedAtOnce(p, cfg, reach: .pending) { return .now(a) }
            // A sign-out's open intent (§13.3 Sign-out): its removals, then the account's cards.
            if ph.account == .r, ph.signOutOpen {
                if pending(p) || ph.deliveredRow != nil {
                    return .begin(.remRemove(Removal.signOut.readback, stop: false, delivered: true, andThen: nil), Removal.signOut.rule)
                }
                if let c = ph.cards.first(where: { $0.a == .r }) { return .begin(.cardEnd(c.id, stop: false), "signOut.end") }
            }
            if let w = stopStep(p, reach: .pending) { return w }
            if scope == .first { return nil }
            let d = desired(p, cfg)
            return reminderStep(p, d, cfg) ?? cardStep(p, d, cfg)
        }
    }

    /// The removals owed at once, without the lock (§13.9): whatever `desired` forbids that a
    /// running Plain must not leave for its pass (a mark, Wants ended, consumed or rung already), a
    /// request a stored +5 made early, and words while the message is hidden.
    func owedAtOnce(_ p: Int, _ cfg: Config, reach: Reach) -> AtOnce? {
        let ph = phones[p]
        let held = pending(p)
        if reach == .pending && !held { return nil }
        let d = desired(p, cfg, cards: false)
        if case .none(let why, let atOnce) = d.request {
            if reach == .owned {
                let req = removalWouldTake(p)
                let row = ph.deliveredRow != nil && (why.row || d.rowGoes != nil)
                if req || row { return AtOnce(why: why, request: req, row: row) }
            } else if atOnce, held, why != .consumed || !callbackPending(p, add: true) {
                // A request pending under consumed while an add's result is still to run is left
                // to that add's second check.
                return AtOnce(why: why, request: true, row: why.row && ph.deliveredRow != nil)
            }
        }
        guard ph.account == .r else { return nil }
        if held, ph.rem == .armed, let r = ph.request, earlyFor(p, r, cfg) {
            return AtOnce(why: .early, request: true, row: false)
        }
        // Words while the message is hidden: Hide removes them at once; afterwards the pass does
        // (a due request removed, one not due replaced with no words, §13.3 step 2).
        if ph.hidden, reach != .pending {
            let words = (held && ph.request?.redacted == false) || (reach != .pending && addComing(p, words: true))
            let row = ph.deliveredRow == .full && (words || reach != .pending)
            if words || row { return AtOnce(why: .words, request: words, row: row) }
        }
        return nil
    }

    /// The stop's open intents (§13.7), each until done: its removal, then its ends. An open stop
    /// intent comes with a stop mark, under which `desired` keeps no request, no row and no card of
    /// the countdown. Its deadline (`.owned`) removes without the lock, an add on its way included.
    func stopStep(_ p: Int, reach: Reach) -> Work? {
        let ph = phones[p]
        if ph.stopRemoveOpen {
            if reach == .owned {
                let req = removalWouldTake(p)
                if req || ph.deliveredRow != nil { return .now(AtOnce(why: .stopMark, request: req, row: ph.deliveredRow != nil)) }
            } else if pending(p) || ph.deliveredRow != nil {
                return .begin(.remRemove(Removal.stopMark.readback, stop: true, delivered: true, andThen: nil), "13.7.queueClosesStop")
            }
        }
        if let id = ph.stopEndOpen.first(where: { id in ph.cards.contains { $0.id == id } }) {
            return .begin(.cardEnd(id, stop: true), "13.7.queueClosesStop")
        }
        return nil
    }

    /// The reminder's part of the pass (§13.3 steps 2 to 4): the row, then the request.
    func reminderStep(_ p: Int, _ d: Desired, _ cfg: Config) -> Work? {
        let ph = phones[p]
        if ph.deliveredRow != nil, let rule = d.rowGoes { return .begin(.rowRemove, rule) }
        func remove(_ why: Removal) -> Work {
            .begin(.remRemove(why.readback, stop: false, delivered: why.row, andThen: nil), why.rule)
        }
        let f = fold(p, cfg)
        guard let req = ph.request, pending(p) else {
            // Nothing pending: an add (step 3) for the end, with the words as they are now.
            if d.add, let n = now(p) { return .begin(.remAdd(fire: server.now + (f.end - n), redacted: ph.hidden), "13.3.add") }
            return nil
        }
        switch d.request {
        case .none(let why, _):
            return remove(why)
        case .unknown(let redacted):
            // No sample: no replace (G2); a request with words of a hidden message goes.
            return redacted && !req.redacted ? remove(.hiddenDue) : nil
        case .ring(let redacted, let late):
            if redacted && !req.redacted && due(p) { return remove(.hiddenDue) }
            guard let n = now(p), let fv = fireView(p) else { return nil }
            if late {
                // The late grace (step 4): ring once, at the next moment, within the grace; a ring
                // that cannot come before the grace ends is removed.
                if fv > n {
                    if n + 1 >= f.end + cfg.grace { return remove(.pastGrace) }
                    if fv > n + 1 {
                        return .begin(.remRemove(Removal.replace.readback, stop: false, delivered: false,
                                                 andThen: Op.Then(fire: server.now + 1, redacted: redacted)), "13.3.graceReplace")
                    }
                }
                return nil
            }
            // Before the end: a request not at the end, or with other words, is replaced; a due one
            // is left as it is, unless it would ring before the end.
            if !due(p) || fv < f.end, fv != f.end || req.redacted != redacted {
                return .begin(.remRemove(Removal.replace.readback, stop: false, delivered: false,
                                         andThen: Op.Then(fire: server.now + (f.end - n), redacted: redacted)), Removal.replace.rule)
            }
            return nil
        }
    }

    /// The cards' part of the pass (§13.4 steps 3 to 7).
    func cardStep(_ p: Int, _ d: Desired, _ cfg: Config) -> Work? {
        let ph = phones[p]
        if let e = d.ends.first { return .begin(.cardEnd(e.id, stop: false), e.rule) }
        let mine = cardsOfR(p)
        if d.needRecord && !recordMatches(p, cfg) { return .writeRecord }
        if !d.needRecord && ph.record != nil && mine.isEmpty { return .deleteRecord }
        if d.start { return .begin(.cardStart(id: ph.nextCardId, w: server.now + ph.wallOffset + 1), "13.4.start") }
        let f = fold(p, cfg)
        let n = now(p)
        for c in mine where !c.pushed {
            let z = n.map { $0 >= f.end } ?? c.content.z
            if c.content.e != f.end || c.content.z != z { return .update(c.id) }
        }
        for c in mine where c.drawn != renderCard(p, staleWall: c.staleWall) || ph.redrawPending.contains(c.id) {
            return .update(c.id)
        }
        // The stale date follows Plain's server-to-wall offset (a hand-set clock, a new sample).
        for c in mine where !c.content.z {
            if let s = staleWallFor(p, c.content.e), s != c.staleWall { return .update(c.id) }
        }
        return nil
    }

    /// A removal submitted now would take something: a request iOS holds or an add on its way, with
    /// no removal after them (calls land in order).
    func removalWouldTake(_ p: Int) -> Bool {
        let ph = phones[p]
        guard ph.request != nil || ph.nCalls.contains(where: \.isAdd) else { return false }
        if case .remove? = ph.nCalls.last { return false }
        return true
    }

    /// An add on its way to iOS with no removal after it (`words`: one with the message's words).
    func addComing(_ p: Int, words: Bool = false) -> Bool {
        for c in phones[p].nCalls.reversed() {
            switch c {
            case .remove: return false
            case .add(_, let redacted, _, _, _, _): if !words || !redacted { return true }
            }
        }
        return false
    }

    // MARK: Executing a removal at once

    /// Makes an owed removal at once, without the effect lock, and records its result, except for
    /// the Can't's first removal (`record` false: its record changes with its journal append, R1b).
    mutating func removeAtOnce(_ p: Int, _ a: AtOnce, _ cfg: Config, _ cov: inout Coverage, record: Bool = true) {
        let ph = phones[p]
        let fired = firedEvidence(p)
        let rang = ph.deliveredRow != nil
        let held = pending(p)
        if a.request { submitRemoval(p) }
        if a.row { phones[p].deliveredRow = nil }
        if record { recordResult(p, .removed(a.why.readback, fired: fired, rang: rang), byOp: false, cfg) }
        switch a.why {
        case .early:
            cov.hit(ph.lock == nil ? "13.3.obsoleteRemoved" : "13.3.obsoleteRemovedNoLock")
        case .words:
            if a.request && !(held && ph.request?.redacted == false) { cov.hit("hide.removesAddInFlight") }
            if held && (due(p) || now(p) == nil) { cov.hit("13.3.hiddenDueRemoved") }
        case .consumed, .rang, .replace:
            cov.hit(a.why.rule)
        default:
            cov.hit(a.why.rule)
            cov.hit("13.9.firstRemoval")
            // §13.3 row 3 (armed, Wants fails: Plain's removal), made at once without the lock.
            if record, ph.rem == .armed, a.request, !fired, a.why.readback == .fired { cov.hit("13.3#3") }
        }
    }

    /// A person's action that ends Wants (sign-out, block, leave, Delete Conversation), or a Hide:
    /// the removals it owes go first, at once, without the lock, before anything waits (§13.9), so
    /// a stalled call never holds them back.
    mutating func removeFirst(_ p: Int, _ cfg: Config, _ cov: inout Coverage, reach: Reach = .owned) {
        while case .now(let a)? = effectWork(p, cfg, .atOnce, reach: reach) {
            removeAtOnce(p, a, cfg, &cov)
        }
    }

    // MARK: The reminder's record: its three writers (G13)

    /// (a) The intent, written as a call is issued: `arming` with the fire moment before an add,
    /// `removing` (with its outcome when decided) before a removal.
    mutating func recordIntent(_ p: Int, _ k: Op.Kind, _ cfg: Config) {
        let new: Rem
        switch k {
        case .remAdd(let fire, let redacted):
            new = .arming(fire: fire)
            phones[p].remFire = fire
            phones[p].remRedacted = redacted
            phones[p].verificationEnd = fold(p, cfg).end
        case .remRemove(let rb, _, _, _):
            guard phones[p].rem != .consumed else { return }
            new = .removing(decidedConsumed: rb == .consumed)
            // Ghost (round 12): the facts at the decision, for the write that resolves it.
            phones[p].trace.intentCause = consumeCause(p, cfg)
        default:
            return
        }
        phones[p].rem = new
        phones[p].traceRem(new, cause: nil)
    }

    enum CallResult {
        /// An add's read-back: pending, failed (an error, notifications off), or gone (it fired, or
        /// a removal took it).
        case added(pending: Bool, failed: Bool, fired: Bool)
        /// A removal's read-back.
        case removed(Readback, fired: Bool, rang: Bool)
    }

    /// (b) A call's result. A removal made at once (`byOp` false) records over `armed` only (and
    /// consumed over none): an intent still open belongs to the call that wrote it.
    mutating func recordResult(_ p: Int, _ r: CallResult, byOp: Bool, _ cfg: Config) {
        let old = phones[p].rem
        var new = old
        switch r {
        case .added(let pending, let failed, let fired):
            new = pending ? .armed : failed ? .none : fired ? .consumed : .none
        case .removed(let rb, let fired, let rang):
            let consumed = rb == .consumed || (rb == .fired && fired) || (rb == .rang && rang)
            switch old {
            case .consumed, .arming: break
            case .armed: new = consumed ? .consumed : .none
            case .removing: if byOp { new = consumed ? .consumed : .none }
            // A removal over none consumes when it rang (a delivered row, or an action on it):
            // the reminder already rang once (G8).
            case .none: if rb == .consumed || rang { new = .consumed }
            }
        }
        guard new != old else { return }
        let cause = consumeCause(p, cfg, resolving: old)
        phones[p].rem = new
        phones[p].traceRem(new, cause: cause)
    }

    // (c) The read-back from iOS's lists is `reconciled`.
}
