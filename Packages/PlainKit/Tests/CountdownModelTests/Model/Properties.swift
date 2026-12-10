// The owner's invariants as executable properties. Three kinds:
// - always: hold in every reachable state;
// - quiescent: hold whenever a phone's Plain is running and has nothing left to do (the pass
//   converged): its effects then equal what the predicates of §13.6 say, from durable facts (G14);
// - eventual: hold after every pending push, read, dispatch and step has run (`completed`).
// Each failure names the property; the explorer attaches the trace that reached it.

struct Failure: Hashable, Sendable, CustomStringConvertible {
    var property: String
    var phone: Int
    var detail: String
    var description: String { "\(property) (p\(phone)): \(detail)" }
}

/// The C14-dependent behaviour the model assumes (§15 C14), each with its device check.
enum Assumptions {
    static let list: [(String, String)] = [
        ("C14 a, c", "An update at the stamp a card already shows is applied and redraws the view from the App Group record as it is now (the app-only half passed 2026-12-10 for local cards; for a pushed card, the channel half)."),
        ("C14 b, d", "A write with a stamp older than the card's is ignored and leaves the card's content as it was, in either arrival order of a push and an app write (passed for app writes; the channel half for pushes)."),
        ("C14 e", "Plain's end ends any card whatever its stamp (passed for local cards; the channel half for a channel-backed card)."),
        ("C14 f", "A push-to-start delivered after the channel stored a newer message gets that message (explored both ways: `lateStartGetsStoredEnd`)."),
        ("iOS", "A pending interval request fires at its moment unless removed; removal and delivery are atomic; reboot keeps pending requests and ends live cards."),
        ("server", "The server folds the same events with the same checks (§13.5), stamps only grow, and an end, once published, is final. Its internals (pool, repairs, quotas) are not in this model: the Go tests cover them."),
    ]
}

extension World {
    // MARK: Always

    func alwaysFailures(_ cfg: Config) -> [Failure] {
        var out: [Failure] = []
        for p in phones.indices {
            let ph = phones[p]
            if ph.rings > 1 || ph.addedAfterRing {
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
            // The tap's answer reaches every card once the effect lock is free and the fast path ran.
            if ph.app != .dead, ph.unlocked, !ph.fastRedraw, ph.fastOp == nil, ph.lock == nil, ph.record != nil {
                for c in mine where ph.tapCards.contains(c.id) && c.drawn.rev < ph.tapRev && !ph.redrawPending.contains(c.id) {
                    out.append(Failure(property: "tapDrawnAtOnce", phone: p,
                                       detail: "card \(c.id) draws revision \(c.drawn.rev), the tap wrote \(ph.tapRev)"))
                }
            }
            // A stop acts at once: once its intents are closed no request is pending, except one an
            // add in flight is about to remove at its second mark check (§13.3).
            if ph.stopLc != nil, !ph.stopRemoveOpen, ph.request != nil {
                var addInFlight = false
                if case .remAdd = ph.op?.kind { addInFlight = true }
                if case .arming = ph.rem { addInFlight = true }
                if !addInFlight {
                    out.append(Failure(property: "stopActsAtOnce", phone: p, detail: "a request is pending under a closed stop"))
                }
            }
        }
        return out
    }

    // MARK: Quiescent

    func quiescent(_ p: Int, _ cfg: Config) -> Bool {
        let ph = phones[p]
        return ph.app != .dead && ph.unlocked && ph.sampled && ph.account == .r && !ph.signOutOpen
            && ph.op == nil && ph.fastOp == nil && !ph.fastRedraw && ph.lock == nil && !ph.nseWaiting
            && !stopWork(p) && ph.journal.isEmpty && queueWork(p, cfg) == nil
    }

    func quiescentFailures(_ p: Int, _ cfg: Config) -> [Failure] {
        var out: [Failure] = []
        func fail(_ name: String, _ d: String) { out.append(Failure(property: name, phone: p, detail: d)) }
        let ph = phones[p]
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
        // Cards equal the predicates.
        for c in ph.cards where c.a != .r { fail("cardOnlyForSignedInAccount", "card \(c.id) belongs to \(c.a)") }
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

    /// The queue's next work does not depend on the wall clock, except the stamp a local card
    /// start takes from it (§13.4 Stamps).
    func wallClockFailures(_ cfg: Config) -> [Failure] {
        var out: [Failure] = []
        for p in phones.indices {
            var other = self
            other.phones[p].wallOffset += 3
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
        all.budget = Budget(taps: 0, senderChanges: 0, crashes: 0, reboots: 0, samples: 99, wallJumps: 0, hides: 0,
                            signOuts: 0, blocks: 0, mutes: 0, swipes: 0, drops: 0, refusals: 0, nse: 99)
        var cov = Coverage()
        // iOS fires a due request at its moment, before any process can start.
        for p in w.phones.indices {
            if let r = w.phones[p].request, w.server.now >= r.fire { w.apply(.fire(p), all, &cov) }
        }
        for p in w.phones.indices {
            if !w.phones[p].unlocked { w.apply(.unlock(p), all, &cov) }
            if w.phones[p].app == .dead { w.apply(.launch(p), all, &cov) }
            if !w.phones[p].sampled { w.apply(.sample(p, 0), all, &cov) }
        }
        var tail: [Ev] = []
        for _ in 0..<600 {
            let evs = w.enabled(all)
            let pick = evs.first { if case .fire = $0 { true } else { false } }
                ?? evs.first { if case .nseStep = $0 { true } else if case .nseDeadline = $0 { true } else { false } }
                ?? evs.first { if case .fastStep = $0 { true } else if case .fastDeadline = $0 { true } else { false } }
                ?? evs.first { if case .appStep = $0 { true } else { false } }
                ?? evs.first { if pushes, case .deliverStart = $0 { true } else { false } }
                ?? evs.first { if pushes, case .deliverContent = $0 { true } else { false } }
                ?? evs.first { if case .queueRead = $0 { true } else { false } }
                ?? evs.first { if case .dispatch(_, true) = $0 { true } else { false } }
            guard let e = pick else { return (w, true, tail) }
            w.apply(e, all, &cov)
            tail.append(e)
            if tail.count > 12 { tail.removeFirst() }
        }
        return (w, false, tail)
    }

    func eventualFailures(_ cfg: Config) -> [Failure] {
        let (w, finished, tail) = completedWithTail(cfg)
        var out: [Failure] = []
        guard finished else {
            return [Failure(property: "progress", phone: 0,
                            detail: "the phones never settle (a livelock); last events: " + tail.map(\.description).joined(separator: " | "))]
        }
        out += w.alwaysFailures(cfg)
        let rPhones = w.phones.indices.filter { w.phones[$0].account == .r && !w.phones[$0].signOutOpen }
        for p in rPhones {
            if !w.quiescent(p, cfg) { out.append(Failure(property: "progress", phone: p, detail: "not quiescent after completion")) }
            out += w.quiescentFailures(p, cfg)
        }
        let serverFold = foldEvents(w.server.log, stored: (1 << UInt64(w.server.log.count)) - 1, cfg)
        for p in rPhones {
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
        }
        if rPhones.count == 2 {
            let a = w.effective(0, cfg), b = w.effective(1, cfg)
            // Stated exception: an answer dropped at the end that counts on its own phone only.
            let localOnly = rPhones.contains { p in
                if case .action = w.effective(p, cfg).1 { return true }
                return false
            }
            if a.0 != b.0 && !localOnly {
                out.append(Failure(property: "answersConverge", phone: 0, detail: "p0 \(a.0), p1 \(b.0)"))
            }
        }
        return out
    }
}
