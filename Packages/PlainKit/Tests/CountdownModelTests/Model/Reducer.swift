// The reducer: which events are enabled, and what each does. Every rule of §13 that acts is one
// branch here, tagged with its table row (`cov.hit`), so the explorer can tell which rows it
// reached and Rules.swift can check the plan's tables against the model.

struct Coverage: Sendable {
    var hits: Set<String> = []
    mutating func hit(_ rule: String) { hits.insert(rule) }
}

/// The queue's next unit of work (§13.3 "One serial owner"): computed from durable facts every
/// time, never planned ahead (G14).
enum Work: Hashable, Sendable {
    case reconcile
    case signOutFinish
    case begin(Op.Kind, String)
    case drain
    case promote
    case writeRecord
    case deleteRecord
    case update(Int)
}

extension World {
    // MARK: Small helpers

    func stopWork(_ p: Int) -> Bool {
        let ph = phones[p]
        let liveEnds = ph.stopEndOpen.contains { id in ph.cards.contains { $0.id == id } }
        return (ph.stopRemoveOpen && (ph.request != nil || ph.deliveredRow != nil)) || liveEnds
    }

    /// Read-back evidence that the reminder fired (§13.3 step 1): a delivered row, or a fire
    /// moment already past.
    func firedEvidence(_ p: Int) -> Bool {
        let ph = phones[p]
        if ph.deliveredRow != nil { return true }
        guard now(p) != nil else { return false }
        return ph.remFire <= server.now
    }

    // MARK: Reconcile (G13: resolve open intents against the system's lists, final fact first)

    func reconciled(_ p: Int, _ cfg: Config) -> Phone {
        var ph = phones[p]
        let f = fold(p, cfg)
        // A stop's removal that is no longer needed or already ran: Plain's own removal.
        if ph.stopRemoveOpen && ph.request == nil && ph.deliveredRow == nil {
            ph.stopRemoveOpen = false
        }
        // A card Plain was ending (its own end or a stop's) that is no longer live is Plain's own
        // end, never gone (G13: the final fact wins over the unfinished intent).
        let liveIds = ph.cards.map(\.id)
        let ownEnded = (ph.ending + ph.stopEndOpen).filter { !liveIds.contains($0) }
        ph.seen.removeAll { ownEnded.contains($0) }
        ph.ending.removeAll { !liveIds.contains($0) }
        ph.stopEndOpen.removeAll { !liveIds.contains($0) }
        switch ph.rem {
        case .arming:
            if ph.request != nil { ph.rem = .armed } else { ph.rem = firedEvidence(p) ? .consumed : .none }
        case .removing(let decided):
            if decided { ph.rem = .consumed }
            else if ph.request != nil { ph.rem = .armed }
            else { ph.rem = firedEvidence(p) || ph.nseMark ? .consumed : .none }
        case .armed:
            if ph.request == nil { ph.rem = .consumed }
        case .none:
            if let r = ph.request { ph.rem = .armed; ph.remFire = r.fire; ph.remRedacted = r.redacted }
        case .consumed:
            break
        }
        // An NSE mark consumes the reminder (§13.3, the extension's removals).
        if ph.nseMark && ph.request == nil && ph.rem != .consumed { ph.rem = .consumed }
        if let v = ph.verificationEnd, f.held, f.end > v { ph.verificationEnd = f.end }
        // Cards (§13.4 card steps 1 and 2).
        if ph.seenBoot != ph.boot { ph.seen = []; ph.seenBoot = ph.boot }
        if ph.seen.contains(where: { id in !liveIds.contains(id) && !ph.ending.contains(id) }) {
            ph.goneBoot = ph.boot
            ph.seen.removeAll { !liveIds.contains($0) }
        }
        for id in liveIds where !ph.seen.contains(id) { ph.seen.append(id) }
        if ph.startIntent != nil { ph.startIntent = nil }
        return ph
    }

    // MARK: The queue's next work

    func queueWork(_ p: Int, _ cfg: Config) -> Work? {
        let ph = phones[p]
        guard ph.app != .dead, ph.unlocked, ph.op == nil, ph.lock == nil else { return nil }
        if reconciled(p, cfg) != ph { return .reconcile }
        if ph.signOutOpen {
            if ph.request != nil || ph.deliveredRow != nil {
                return .begin(.remRemove(decidedConsumed: false, stop: false, nse: false, delivered: true, andThen: nil), "signOut.remove")
            }
            if let c = ph.cards.first(where: { $0.a == .r }) { return .begin(.cardEnd(c.id, stop: false), "signOut.end") }
            return .signOutFinish
        }
        // A stop's open intents are closed before anything a later entry causes (§13.7).
        if ph.stopRemoveOpen, ph.request != nil || ph.deliveredRow != nil {
            return .begin(.remRemove(decidedConsumed: false, stop: true, nse: false, delivered: true, andThen: nil), "13.7.queueClosesStop")
        }
        if let id = ph.stopEndOpen.first(where: { id in ph.cards.contains { $0.id == id } }) {
            return .begin(.cardEnd(id, stop: true), "13.7.queueClosesStop")
        }
        if !ph.journal.isEmpty { return .drain }
        let f = fold(p, cfg)
        if f.held, ph.actions.contains(where: \.unread) { return .promote }
        if let w = reminderWork(p, cfg) { return w }
        if let w = cardWork(p, cfg) { return w }
        return nil
    }

    func reminderWork(_ p: Int, _ cfg: Config) -> Work? {
        let ph = phones[p]
        guard ph.account == .r else { return nil }
        let f = fold(p, cfg)
        let n = now(p)
        let remove = { (decided: Bool, nse: Bool, delivered: Bool, rule: String) -> Work in
            .begin(.remRemove(decidedConsumed: decided, stop: false, nse: nse, delivered: delivered, andThen: nil), rule)
        }
        if let req = ph.request {
            if ph.nseMark { return remove(false, true, false, "13.3.nseMarkRemoves") }
            if let n, n >= f.end + cfg.grace { return remove(true, false, true, "13.3.pastGrace") }
            if !wants(p, cfg) { return remove(false, false, true, "13.3#3") }
            if ph.hidden && !req.redacted && (due(p) || n == nil) { return remove(false, false, true, "13.3.hiddenDueRemoved") }
            guard let n, let fv = fireView(p) else { return nil }
            if n >= f.end {
                // The late grace (§13.3 step 4): ring once, at the next moment, within the grace;
                // a ring that cannot come before the grace ends is removed.
                if fv > n {
                    if n + 1 >= f.end + cfg.grace { return remove(true, false, true, "13.3.pastGrace") }
                    if fv > n + 1 {
                        return .begin(.remRemove(decidedConsumed: false, stop: false, nse: false, delivered: false,
                                                 andThen: Op.Then(fire: server.now + 1, redacted: ph.hidden)), "13.3.graceReplace")
                    }
                }
                return nil
            }
            if !due(p), fv != f.end || req.redacted != ph.hidden {
                return .begin(.remRemove(decidedConsumed: false, stop: false, nse: false, delivered: false,
                                         andThen: Op.Then(fire: server.now + (f.end - n), redacted: ph.hidden)), "13.3#2")
            }
            return nil
        }
        if ph.rem == .none, armable(p, cfg), let n, !ph.nseMark {
            return .begin(.remAdd(fire: server.now + (f.end - n), redacted: ph.hidden), "13.3.add")
        }
        return nil
    }

    func cardWork(_ p: Int, _ cfg: Config) -> Work? {
        let ph = phones[p]
        let f = fold(p, cfg)
        // Row 8a: another account, no account, a stop mark.
        for c in ph.cards where c.a != ph.account || ph.account != .r || (c.a == .r && ph.stopMark) {
            return .begin(.cardEnd(c.id, stop: false), "13.4#8a")
        }
        let mine = cardsOfR(p)
        let pushed = mine.filter(\.pushed).sorted { $0.id < $1.id }
        let local = mine.filter { !$0.pushed }
        // Row 3: a local card under a pushed one.
        if !pushed.isEmpty, let l = local.first { return .begin(.cardEnd(l.id, stop: false), "13.4#3") }
        // Row 14: a second pushed card.
        if pushed.count > 1 { return .begin(.cardEnd(pushed[1].id, stop: false), "13.4#14") }
        // Row 7: CardKept fails. Row 8: an unmatched pushed card is kept (the countdown not held).
        for c in mine where f.held && !cardKept(p, pushed: c.pushed, cfg) {
            return .begin(.cardEnd(c.id, stop: false), "13.4#7")
        }
        // Unverified local cards (§13.4 Stamps).
        for c in local where !ph.verified.contains(c.id) { return .begin(.cardEnd(c.id, stop: false), "13.4.unverifiedEnded") }
        let startable = cardStartable(p, cfg)
        let needRecord = f.held && (!mine.isEmpty || startable)
        if needRecord && !recordMatches(p, cfg) { return .writeRecord }
        if !needRecord && ph.record != nil && mine.isEmpty { return .deleteRecord }
        if startable { return .begin(.cardStart(id: ph.nextCardId, w: server.now + ph.wallOffset + 1), "13.4.start") }
        let n = now(p)
        for c in local {
            let z = n.map { $0 >= f.end } ?? c.content.z
            if c.content.e != f.end || c.content.z != z { return .update(c.id) }
        }
        for c in mine where c.drawn != render(p) || ph.redrawPending.contains(c.id) {
            return .update(c.id)
        }
        return nil
    }

    // MARK: Enabled events

    func blocksTick(_ cfg: Config) -> Bool {
        for p in phones.indices {
            let ph = phones[p]
            if let r = ph.request, server.now >= r.fire { return true }
            if ph.nseWaiting { return true }
            if ph.app != .dead {
                if ph.fastOp != nil || stopWork(p) { return true }
                if ph.fastRedraw && ph.lock == nil { return true }
                // A running Plain removes a request under an NSE mark at once (§13.3).
                if ph.unlocked && ph.nseMark && ph.request != nil { return true }
            }
        }
        return false
    }

    func allowed(_ e: Ev, _ cfg: Config) -> Bool {
        guard cfg.families.contains(e.family) else { return false }
        if e.counted && Int(used[e.family.rawValue]) >= cfg.budget.limit(e.family) { return false }
        return true
    }

    func enabled(_ cfg: Config) -> [Ev] {
        // iOS fires a request at its moment, before anything else at that moment.
        let dueFires = phones.indices.compactMap { p -> Ev? in
            guard let r = phones[p].request, server.now >= r.fire else { return nil }
            return .fire(p)
        }
        if !dueFires.isEmpty { return dueFires }
        var out: [Ev] = []
        func add(_ e: Ev) { if allowed(e, cfg) { out.append(e) } }
        if server.now < cfg.maxTime && !blocksTick(cfg) { add(.tick) }
        if server.log.count < 8 {
            if cfg.senderEvents.contains(.extend) { add(.extend) }
            if cfg.senderEvents.contains(.cancel) { add(.cancel) }
            if cfg.senderEvents.contains(.unsend) { add(.unsend) }
            if cfg.senderEvents.contains(.replace) { add(.replace) }
        }
        if cfg.tierB && !server.tornDown && cfg.senderEvents.contains(.deleted) { add(.senderDeleted) }
        for p in phones.indices {
            let ph = phones[p]
            let full = p == 0 || cfg.phoneOneFull
            let alive = ph.app != .dead
            // Answering (both phones).
            if ph.unlocked {
                for v in cfg.tapValues { add(.tap(p, v)) }
            }
            if alive, ph.sampled, ph.account == .r, ph.actions.contains(where: { $0.sent == .queued }) {
                add(.dispatch(p, true)); add(.dispatch(p, false))
            }
            if alive, ph.unlocked, ph.account == .r {
                let all: UInt64 = (1 << UInt64(server.log.count)) - 1
                if ph.stored & all != all {
                    add(.queueRead(p))
                    if cfg.individualDelivery && full {
                        for i in server.log.indices where ph.stored & (1 << UInt64(i)) == 0 { add(.deliver(p, i)) }
                    }
                }
            }
            if queueWork(p, cfg) != nil || ph.op != nil && ph.lock == .queue { add(.appStep(p)) }
            if !ph.sampled { add(.sample(p, 0)) }
            // The tap's fast path is part of the app (both phones).
            if alive, ph.unlocked {
                if ph.fastOp != nil || ((stopWork(p) || ph.fastRedraw) && ph.lock == nil) { add(.fastStep(p)) }
                if ph.fastOp == nil, stopWork(p), ph.lock != nil, ph.lock != .fast { add(.fastDeadline(p)) }
            }
            if !full { continue }
            if ph.sampled { add(.sample(p, ph.skew == 0 ? -1 : 0)) }
            // Extensions.
            if !ph.nseWaiting {
                for i in server.log.indices where ph.nseDone & (1 << UInt64(i)) == 0 {
                    switch server.log[i].kind {
                    case .cancel, .replace: add(.nsePush(p, i))
                    default: break
                    }
                }
            } else {
                if ph.lock == nil { add(.nseStep(p)) } else { add(.nseDeadline(p)) }
            }
            // Pushes.
            if server.startInFlight[p] { add(.deliverStart(p)) }
            for i in server.contents.indices where server.contentInFlight[p] & (1 << UInt32(i)) != 0 {
                add(.deliverContent(p, i))
            }
            // iOS and the person.
            if ph.request != nil { add(.dropRequest(p)) }
            for c in ph.cards { add(.swipe(p, c.id)) }
            if alive { add(.crash(p)) }
            if ph.app != .foreground { add(.launch(p)) }
            if ph.app == .foreground { add(.background(p)) }
            add(.reboot(p))
            if !ph.unlocked { add(.unlock(p)) }
            if ph.sampled { add(.wallJump(p, 2)) }
            if alive {
                add(ph.hidden ? .unhide(p) : .hide(p))
                if ph.account == .r && !ph.signOutOpen { add(.signOut(p)) }
                if ph.account == .none && !ph.signOutOpen { add(.signIn(p, .r)); add(.signIn(p, .other)) }
                add(ph.blocked ? .unblock(p) : .block(p))
                if !ph.muted { add(.mute(p)) }
            }
        }
        return out
    }

    // MARK: Apply

    mutating func apply(_ e: Ev, _ cfg: Config, _ cov: inout Coverage) {
        if e.counted { used[e.family.rawValue] &+= 1 }
        switch e {
        case .tick:
            server.now += 1
            for p in phones.indices {
                let f = fold(p, cfg)
                if f.held, server.now == f.end, phones[p].app == .dead, !cardsOfR(p).isEmpty {
                    cov.hit("13.4#13")
                }
            }
            server.publish(cfg)
        case .extend: senderSends(.extend, cfg)
        case .cancel: senderSends(.cancel, cfg)
        case .unsend: senderSends(.unsend, cfg)
        case .replace: senderSends(.replace, cfg)
        case .senderDeleted:
            server.tornDown = true
            server.publish(cfg)
        case .deliver(let p, let i):
            phones[p].stored |= 1 << UInt64(i)
        case .queueRead(let p):
            phones[p].stored = (1 << UInt64(server.log.count)) - 1
        case .deliverStart(let p):
            server.startInFlight[p] = false
            deliverStart(p, cfg, &cov)
        case .deliverContent(let p, let i):
            server.contentInFlight[p] &= ~(1 << UInt32(i))
            deliverContent(p, server.contents[i], &cov)
        case .tap(let p, let v):
            tap(p, v, cfg, &cov)
        case .appStep(let p):
            appStep(p, cfg, &cov)
        case .fastStep(let p):
            fastStep(p, cfg, &cov)
        case .fastDeadline(let p):
            stopWithoutLock(p, &cov)
        case .nsePush(let p, let i):
            phones[p].nseDone |= 1 << UInt64(i)
            nseRun(p, i, cfg, &cov)
        case .nseStep(let p):
            phones[p].request = nil
            phones[p].nseWaiting = false
            cov.hit("nse.lock")
        case .nseDeadline(let p):
            phones[p].request = nil
            phones[p].nseWaiting = false
            cov.hit("nse.deadline")
        case .dispatch(let p, let accepted):
            dispatch(p, accepted, cfg, &cov)
        case .fire(let p):
            fire(p, &cov)
        case .swipe(let p, let id):
            phones[p].cards.removeAll { $0.id == id }
        case .dropRequest(let p):
            phones[p].request = nil
        case .crash(let p):
            crash(p)
        case .launch(let p):
            wake(p)
            phones[p].app = .foreground
        case .background(let p):
            phones[p].app = .background
        case .reboot(let p):
            if phones[p].nseWaiting && phones[p].request != nil { phones[p].orphaned = true }
            crash(p)
            phones[p].nseWaiting = false
            phones[p].tapCards = []
            if !phones[p].cards.isEmpty { cov.hit("13.4#12") }
            phones[p].cards = []
            phones[p].sampled = false
            phones[p].skew = 0
            phones[p].mark = 0
            phones[p].boot += 1
            phones[p].unlocked = false
        case .unlock(let p):
            phones[p].unlocked = true
        case .sample(let p, let k):
            phones[p].sampled = true
            phones[p].skew = k
        case .wallJump(let p, let d):
            phones[p].wallOffset += d
        case .hide(let p):
            phones[p].hidden = true
        case .unhide(let p):
            phones[p].hidden = false
        case .signOut(let p):
            phones[p].signOutOpen = true
        case .signIn(let p, let a):
            phones[p].account = a
        case .block(let p):
            phones[p].blocked = true
            phones[p].journal.append(Entry(lc: phones[p].nextLc, kind: .cut))
            phones[p].nextLc += 1
        case .unblock(let p):
            phones[p].blocked = false
        case .mute(let p):
            phones[p].muted = true
        case .settled:
            break
        }
        // Ghost: an orphaned removal ends when its request is gone or Plain runs again (a running
        // process does an owed removal before time moves: `blocksTick`).
        for p in phones.indices where phones[p].orphaned {
            if phones[p].request == nil || (phones[p].app != .dead && phones[p].unlocked) { phones[p].orphaned = false }
        }
        // The used high-water mark (G2): every value used raises it, so server now never goes back.
        for p in phones.indices where phones[p].sampled {
            let n = max(server.now + phones[p].skew, phones[p].mark)
            if n < phones[p].lastNow, phones[p].boot == phones[p].lastNowBoot { phones[p].badClock = true }
            phones[p].mark = n
            phones[p].lastNow = n
            phones[p].lastNowBoot = phones[p].boot
        }
    }

    mutating func senderSends(_ k: SEvent.Kind, _ cfg: Config) {
        server.log.append(SEvent(kind: k, at: server.now))
        server.publish(cfg)
    }

    /// A process start: the first pass redraws every live card once (§13.4 row 4).
    mutating func wake(_ p: Int) {
        if phones[p].app == .dead {
            phones[p].redrawPending = phones[p].cards.map(\.id)
            phones[p].app = .background
        }
    }

    mutating func crash(_ p: Int) {
        // A removal owed (a stop's, or one under the NSE's mark) dies with the process: residual R1.
        if phones[p].request != nil && (phones[p].stopRemoveOpen || phones[p].nseMark) { phones[p].orphaned = true }
        phones[p].app = .dead
        phones[p].op = nil
        phones[p].fastOp = nil
        phones[p].fastRedraw = false
        phones[p].redrawPending = []
        if phones[p].lock == .queue || phones[p].lock == .fast { phones[p].lock = nil }
    }

    // MARK: Pushes

    mutating func deliverStart(_ p: Int, _ cfg: Config, _ cov: inout Coverage) {
        var content = server.contents[0]
        var missed = false
        if let last = server.contents.last, last.w > content.w {
            if cfg.lateStartGetsStoredEnd {
                if last.end { cov.hit("C14f.startGetsStoredEnd"); return }
                content = last
            } else {
                missed = true
            }
        }
        let id = phones[p].nextCardId
        phones[p].nextCardId += 1
        phones[p].cards.append(Card(id: id, pushed: true, a: .r, content: content, stamp: content.w, drawn: render(p),
                                    missedContent: missed))
        cov.hit("13.4#1")
        if !fold(p, cfg).held { cov.hit("13.4#8") }
    }

    mutating func deliverContent(_ p: Int, _ c: Content, _ cov: inout Coverage) {
        let drawn = render(p)
        for i in phones[p].cards.indices.reversed() where phones[p].cards[i].pushed {
            guard c.w >= phones[p].cards[i].stamp else { cov.hit("stamp.olderIgnored"); continue }
            if c.end {
                phones[p].cards.remove(at: i)
                cov.hit("13.4#10")
            } else {
                phones[p].cards[i].content = c
                phones[p].cards[i].stamp = c.w
                phones[p].cards[i].drawn = drawn
                cov.hit("13.4#6")
            }
        }
    }

    // MARK: Taps (§13.7)

    mutating func tap(_ p: Int, _ v: Ans, _ cfg: Config, _ cov: inout Coverage) {
        let lc = phones[p].nextLc
        phones[p].nextLc += 1
        wake(p)
        guard signedInR(p) else {
            phones[p].actions.append(Action(lc: lc, value: v, moment: nil, sent: .ignored))
            cov.hit("tap.staleAccountIgnored")
            return
        }
        let f = fold(p, cfg)
        let n = now(p)
        let postEnd = v == .none && f.held && f.state == .running && n.map { $0 >= f.end } == true
        phones[p].journal.append(Entry(lc: lc, kind: .tap(v, moment: n, postEnd: postEnd, unread: !f.held)))
        if v == .cant {
            phones[p].stopLc = lc
            phones[p].stopMark = true
            phones[p].stopRemoveOpen = true
            phones[p].stopEndOpen = phones[p].cards.filter { $0.a == .r }.map(\.id)
            cov.hit("13.7.stop")
        }
        if phones[p].record != nil || !cardsOfR(p).isEmpty {
            writeRecord(p, cfg)
            phones[p].tapRev = phones[p].record?.rev ?? 0
            phones[p].tapCards = cardsOfR(p).map(\.id)
            if phones[p].record?.sel != v { phones[p].badTap = true }
            if !cardsOfR(p).isEmpty { phones[p].fastRedraw = true }
        }
    }

    mutating func writeRecord(_ p: Int, _ cfg: Config) {
        phones[p].revCounter += 1
        phones[p].record = computeRecord(p, cfg, rev: phones[p].revCounter)
    }

    mutating func fastStep(_ p: Int, _ cfg: Config, _ cov: inout Coverage) {
        if phones[p].fastOp != nil {
            advance(p, holder: .fast, cfg, &cov)
            return
        }
        let ph = phones[p]
        if ph.stopRemoveOpen, ph.request != nil || ph.deliveredRow != nil {
            begin(p, .remRemove(decidedConsumed: false, stop: true, nse: false, delivered: true, andThen: nil), holder: .fast, cfg, &cov)
            return
        }
        if let id = ph.stopEndOpen.first(where: { id in ph.cards.contains { $0.id == id } }) {
            begin(p, .cardEnd(id, stop: true), holder: .fast, cfg, &cov)
            return
        }
        if ph.fastRedraw {
            // The tap's redraw waits for the effect lock, then redraws every card of (a, c).
            for c in cardsOfR(p) { redraw(p, c.id, cfg, &cov) }
            phones[p].fastRedraw = false
            cov.hit("13.7.tapRedraw")
        }
    }

    /// The stop's fast path at its deadline: the effect lock is held by a stalled call, so the
    /// stop removes and ends without it (§13.7). An add in flight checks the stop mark after its
    /// call (§13.3), and a newer In's pass adds again, so acting without the lock is safe.
    mutating func stopWithoutLock(_ p: Int, _ cov: inout Coverage) {
        if phones[p].stopRemoveOpen {
            let evidence = firedEvidence(p)
            phones[p].request = nil
            phones[p].deliveredRow = nil
            switch phones[p].rem {
            case .armed: phones[p].rem = evidence ? .consumed : .none
            default: break
            }
            phones[p].stopRemoveOpen = false
        }
        for id in phones[p].stopEndOpen {
            phones[p].cards.removeAll { $0.id == id }
            phones[p].seen.removeAll { $0 == id }
        }
        phones[p].stopEndOpen = []
        cov.hit("13.7.stopDeadline")
    }

    // MARK: NSE (§13.3, the extension's removals)

    mutating func nseRun(_ p: Int, _ i: Int, _ cfg: Config, _ cov: inout Coverage) {
        let ph = phones[p]
        guard ph.account == .r, let v = ph.verificationEnd, server.log[i].at < v else {
            cov.hit("nse.noRecordNoRemoval")
            return
        }
        phones[p].nseMark = true
        phones[p].nseWaiting = true
        cov.hit("nse.mark")
    }

    // MARK: Outbox

    mutating func dispatch(_ p: Int, _ accepted: Bool, _ cfg: Config, _ cov: inout Coverage) {
        guard let i = phones[p].actions.firstIndex(where: { $0.sent == .queued }) else { return }
        let a = phones[p].actions[i]
        let f = fold(p, cfg)
        if f.held, !a.postEnd, let n = now(p), n >= f.end {
            phones[p].actions[i].sent = .dropped
            cov.hit("outbox.droppedLate")
            return
        }
        guard accepted else {
            phones[p].actions[i].sent = .refused
            cov.hit("outbox.refused")
            return
        }
        server.log.append(SEvent(kind: .answer(a.value, phone: p, lc: a.lc), at: server.now))
        phones[p].actions[i].sent = .sent(server.log.count - 1)
        server.publish(cfg)
    }

    // MARK: iOS fires

    mutating func fire(_ p: Int, _ cov: inout Coverage) {
        guard let r = phones[p].request else { return }
        let ph = phones[p]
        if ph.orphaned {
            phones[p].orphanRings += 1
        } else if case .arming = ph.rem {} else if ph.stopMark || ph.nseMark {
            phones[p].badRing = "rang after a stop or NSE mark, with no add in flight"
        }
        if ph.rings >= 1 { phones[p].badRing = "rang twice" }
        phones[p].rings += 1
        phones[p].deliveredRow = r.redacted ? .redacted : .full
        phones[p].request = nil
        phones[p].op?.sawFire = true
        phones[p].fastOp?.sawFire = true
        cov.hit("fire")
    }

    // MARK: The queue

    mutating func appStep(_ p: Int, _ cfg: Config, _ cov: inout Coverage) {
        if phones[p].op != nil {
            advance(p, holder: .queue, cfg, &cov)
            return
        }
        guard let w = queueWork(p, cfg) else { return }
        switch w {
        case .reconcile:
            let before = phones[p]
            phones[p] = reconciled(p, cfg)
            if case .armed = before.rem, phones[p].rem == .consumed { cov.hit("13.3#5") }
            if before.goneBoot != phones[p].goneBoot { cov.hit("13.4#11") }
        case .signOutFinish:
            phones[p].record = nil
            if phones[p].rem == .armed { phones[p].rem = .none }
            phones[p].account = .none
            phones[p].signOutOpen = false
            cov.hit("signOut")
        case .begin(let k, let rule):
            cov.hit(rule)
            begin(p, k, holder: .queue, cfg, &cov)
        case .drain:
            drain(p, cfg, &cov)
        case .promote:
            for i in phones[p].actions.indices { phones[p].actions[i].unread = false }
            cov.hit("13.2.promote")
        case .writeRecord:
            writeRecord(p, cfg)
        case .deleteRecord:
            phones[p].record = nil
        case .update(let id):
            redraw(p, id, cfg, &cov)
            phones[p].redrawPending.removeAll { $0 == id }
        }
    }

    mutating func drain(_ p: Int, _ cfg: Config, _ cov: inout Coverage) {
        let e = phones[p].journal.removeFirst()
        switch e.kind {
        case .cut:
            phones[p].cutLc = e.lc
            cov.hit("G11.cut")
        case .tap(let v, let moment, let postEnd, let unread):
            let f = fold(p, cfg)
            var a = Action(lc: e.lc, value: v, moment: moment)
            if !signedInR(p) {
                a.sent = .ignored
            } else if unread {
                a.unread = !f.held
            } else if postEnd {
                a.postEnd = true
            } else {
                let valid = answerable(p, cfg) && (phones[p].sampled ? running(p, cfg) : true)
                if !valid {
                    a.sent = .ignored
                    cov.hit("13.7.ignored")
                } else if v.isInOrLate, let s = phones[p].stopLc, e.lc > s {
                    phones[p].stopLc = nil
                    phones[p].stopMark = false
                    phones[p].stopRemoveOpen = false
                    phones[p].stopEndOpen = []
                    cov.hit("13.7.stopCleared")
                }
            }
            phones[p].actions.append(a)
        }
        if phones[p].record != nil { writeRecord(p, cfg) }
    }

    // MARK: Ops (G13: intent, call, result) under the effect lock

    mutating func begin(_ p: Int, _ k: Op.Kind, holder: Holder, _ cfg: Config, _ cov: inout Coverage) {
        phones[p].lock = holder
        let f = fold(p, cfg)
        switch k {
        case .remAdd(let fire, let redacted):
            if phones[p].stopMark || phones[p].nseMark {
                phones[p].lock = nil
                return
            }
            phones[p].rem = .arming(fire: fire)
            phones[p].remFire = fire
            phones[p].remRedacted = redacted
            phones[p].verificationEnd = f.end
        case .remRemove(let decided, _, _, _, _):
            if phones[p].rem != .consumed { phones[p].rem = .removing(decidedConsumed: decided) }
        case .cardEnd(let id, _):
            phones[p].ending.append(id)
        case .cardStart(let id, _):
            if phones[p].stopMark {
                phones[p].lock = nil
                return
            }
            phones[p].startIntent = id
        }
        let o = Op(kind: k)
        if holder == .queue { phones[p].op = o } else { phones[p].fastOp = o }
    }

    mutating func advance(_ p: Int, holder: Holder, _ cfg: Config, _ cov: inout Coverage) {
        guard var o = holder == .queue ? phones[p].op : phones[p].fastOp else { return }
        let f = fold(p, cfg)
        var done = false
        var next: Op?
        if o.phase == 0 {
            switch o.kind {
            case .remAdd(let fire, let redacted):
                if phones[p].rings > 0 { phones[p].addedAfterRing = true }
                phones[p].request = Request(fire: fire, redacted: redacted)
            case .remRemove(_, _, _, let delivered, _):
                o.sawFire = o.sawFire || firedEvidence(p)
                phones[p].request = nil
                if delivered { phones[p].deliveredRow = nil }
            case .cardEnd(let id, _):
                phones[p].cards.removeAll { $0.id == id }
            case .cardStart(let id, let w):
                let card = Card(id: id, pushed: false, a: .r,
                                content: Content(e: f.end, z: false, w: w - 1, end: false),
                                stamp: server.now + phones[p].wallOffset, drawn: render(p))
                phones[p].cards.append(card)
                phones[p].nextCardId = id + 1
            }
            o.phase = 1
        } else {
            done = true
            switch o.kind {
            case .remAdd:
                if phones[p].request != nil {
                    if phones[p].everArmed { cov.hit("13.3#7") }
                    phones[p].rem = .armed
                    phones[p].everArmed = true
                    cov.hit("13.3#1")
                } else {
                    phones[p].rem = .consumed
                }
                if phones[p].nseMark, phones[p].request != nil {
                    phones[p].request = nil
                    phones[p].rem = .consumed
                    cov.hit("13.3.nseMarkAfterAdd")
                }
                if phones[p].stopMark, phones[p].request != nil {
                    phones[p].request = nil
                    phones[p].rem = o.sawFire ? .consumed : .none
                    cov.hit("13.3.stopMarkAfterAdd")
                }
            case .remRemove(let decided, let stop, let nse, _, let andThen):
                if decided || phones[p].rem == .consumed || nse || o.sawFire {
                    phones[p].rem = .consumed
                    cov.hit(decided ? "13.3.graceConsumed" : "13.3#5")
                } else {
                    phones[p].rem = .none
                    cov.hit(andThen == nil ? "13.3#3" : "13.3#2")
                }
                if stop { phones[p].stopRemoveOpen = false }
                if let t = andThen, phones[p].rem == .none {
                    next = Op(kind: .remAdd(fire: t.fire, redacted: t.redacted))
                }
            case .cardEnd(let id, let stop):
                phones[p].ending.removeAll { $0 == id }
                phones[p].seen.removeAll { $0 == id }
                if stop { phones[p].stopEndOpen.removeAll { $0 == id } }
                cov.hit(stop ? "13.7.stopEnd" : "card.ended")
            case .cardStart(let id, let w):
                if let i = phones[p].cards.firstIndex(where: { $0.id == id }) {
                    if w >= phones[p].cards[i].stamp {
                        phones[p].cards[i].content.w = w
                        phones[p].cards[i].stamp = w
                        phones[p].cards[i].drawn = render(p)
                    }
                    if phones[p].cards[i].content.w == w {
                        phones[p].verified.append(id)
                        cov.hit("13.4#2")
                    } else {
                        cov.hit("13.4.unverified")
                    }
                    phones[p].seen.append(id)
                }
                phones[p].startIntent = nil
                if phones[p].stopMark, phones[p].cards.contains(where: { $0.id == id }) {
                    next = Op(kind: .cardEnd(id, stop: false))
                    phones[p].ending.append(id)
                }
            }
        }
        if done {
            if var n = next {
                // Chained under the same lock: a replace's add, or the undo of a start under a stop.
                if case .remAdd(let fire, let redacted) = n.kind {
                    if phones[p].stopMark || phones[p].nseMark {
                        release(p, holder)
                        return
                    }
                    phones[p].rem = .arming(fire: fire)
                    phones[p].remFire = fire
                    phones[p].remRedacted = redacted
                    phones[p].verificationEnd = f.end
                }
                n.phase = 0
                if holder == .queue { phones[p].op = n } else { phones[p].fastOp = n }
                return
            }
            release(p, holder)
        } else {
            if holder == .queue { phones[p].op = o } else { phones[p].fastOp = o }
        }
    }

    mutating func release(_ p: Int, _ holder: Holder) {
        if holder == .queue { phones[p].op = nil } else { phones[p].fastOp = nil }
        phones[p].lock = nil
    }

    /// A redraw (§13.4): a local card is written at its own stamp with the fold's end and zero; a
    /// pushed card is re-sent its own content at its own stamp. Either way the view reads the
    /// App Group record now (device check C14 a, c). Takes and releases the effect lock at once.
    mutating func redraw(_ p: Int, _ id: Int, _ cfg: Config, _ cov: inout Coverage) {
        guard let i = phones[p].cards.firstIndex(where: { $0.id == id }) else { return }
        let f = fold(p, cfg)
        var c = phones[p].cards[i]
        if !c.pushed {
            guard c.content.w >= c.stamp else { return }
            let z = now(p).map { $0 >= f.end } ?? c.content.z
            if c.content.e != f.end || c.content.z != z { cov.hit("13.4#5") }
            c.content.e = f.end
            c.content.z = z
        }
        c.drawn = render(p)
        phones[p].cards[i] = c
        cov.hit("13.4#4")
    }
}

extension Server {
    /// The publisher (§13.5): publishes the row's current state; a new content takes a new stamp,
    /// strictly above the last; an end, once published, is final.
    mutating func publish(_ cfg: Config) {
        guard cfg.tierB, let last = contents.last, !last.end else { return }
        let all: UInt64 = (1 << UInt64(log.count)) - 1
        let f = foldEvents(log, stored: all, cfg)
        if f.state == .running, now >= f.end { zeroFor = f.end }
        let settled = now >= f.end + cfg.settleAfter
        let isEnd = tornDown || f.state != .running || settled
        let z = zeroFor == f.end
        guard f.end != last.e || z != last.z || isEnd != last.end else { return }
        contents.append(Content(e: f.end, z: z, w: max(now, last.w + 1), end: isEnd))
        let bit = UInt32(1) << UInt32(contents.count - 1)
        for p in contentInFlight.indices { contentInFlight[p] |= bit }
    }
}
