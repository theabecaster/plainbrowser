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
    case leaveCut
    case writeRecord
    case deleteRecord
    case update(Int)
}

extension World {
    // MARK: Small helpers

    /// Plain's process runs: in the foreground, or in the background with an assertion.
    func runs(_ p: Int) -> Bool {
        let a = phones[p].app
        return (a == .foreground || a == .running) && phones[p].unlocked
    }

    func stopWork(_ p: Int) -> Bool {
        let ph = phones[p]
        let liveEnds = ph.stopEndOpen.contains { id in ph.cards.contains { $0.id == id } }
        return (ph.stopRemoveOpen && (pending(p) || ph.deliveredRow != nil)) || liveEnds
    }

    /// Read-back evidence that the reminder fired (§13.3 step 1): a delivered row, or a fire
    /// moment already past.
    func firedEvidence(_ p: Int) -> Bool {
        let ph = phones[p]
        if ph.deliveredRow != nil { return true }
        guard now(p) != nil else { return false }
        return ph.remFire <= server.now
    }

    /// A request iOS still holds and no removal has been submitted for.
    func pending(_ p: Int) -> Bool { phones[p].request != nil && !phones[p].removalInFlight }

    /// R1 ordering (2): this process's own add reached iOS and its result (the second mark and
    /// `Wants` check) has not run, while a stop, a mark or a change already ended `Wants`. Every
    /// other owed removal is made at once by a running process (the lock-free removal), so it
    /// cannot be owed when the process dies or is suspended.
    func addUnchecked(_ p: Int, _ cfg: Config) -> Bool {
        let ph = phones[p]
        guard pending(p) else { return false }
        var landed = false
        if let o = ph.op, case .remAdd = o.kind, o.phase == 1 { landed = true }
        if let o = ph.fastOp, case .remAdd = o.kind, o.phase == 1 { landed = true }
        return landed && (ph.stopMark || ph.nseMark || ph.signOutOpen || ph.deliveredRow != nil
                          || (fold(p, cfg).held && !wants(p, cfg)))
    }

    /// Work a running process does at once (its own computation takes no time): unstarted queue
    /// work, a step whose call returned, a removal (removals need no time and never stall, G2),
    /// the tap's fast path with the lock free.
    func instantWork(_ p: Int, _ cfg: Config) -> Bool {
        let ph = phones[p]
        guard runs(p) else { return false }
        if let o = ph.op, o.phase == 1 || o.kind.isRemoval { return true }
        if let o = ph.fastOp, o.phase == 1 || o.kind.isRemoval { return true }
        if ph.op == nil, ph.lock == nil, queueWork(p, cfg) != nil { return true }
        if ph.fastOp == nil, ph.lock == nil, stopWork(p) || ph.fastRedraw { return true }
        return false
    }

    // MARK: Reconcile (G13: resolve open intents against the system's lists, final fact first)

    func reconciled(_ p: Int, _ cfg: Config) -> Phone {
        var ph = phones[p]
        let f = fold(p, cfg)
        // A stop's removal that is no longer needed or already ran: Plain's own removal.
        if ph.stopRemoveOpen && !pending(p) && ph.deliveredRow == nil {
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
            // The final fact first (G13): a request still pending means the removal never ran;
            // the pass decides again.
            if ph.request != nil { ph.rem = .armed }
            else if decided { ph.rem = .consumed }
            else { ph.rem = firedEvidence(p) || ph.nseMark ? .consumed : .none }
        case .armed:
            if ph.request == nil { ph.rem = .consumed }
        case .none:
            if let r = ph.request { ph.rem = .armed; ph.remFire = r.fire; ph.remRedacted = r.redacted }
            // A delivered row read back: it fired after Plain recorded its own removal (R1
            // ordering (1)); consumed for good, never added again (G8).
            else if ph.deliveredRow != nil { ph.rem = .consumed }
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
        guard runs(p), ph.op == nil, ph.lock == nil else { return nil }
        if reconciled(p, cfg) != ph { return .reconcile }
        if ph.signOutOpen {
            if pending(p) || ph.deliveredRow != nil {
                return .begin(.remRemove(decidedConsumed: false, stop: false, nse: false, delivered: true, andThen: nil), "signOut.remove")
            }
            if let c = ph.cards.first(where: { $0.a == .r }) { return .begin(.cardEnd(c.id, stop: false), "signOut.end") }
            return .signOutFinish
        }
        // A stop's open intents are closed before anything a later entry causes (§13.7).
        if ph.stopRemoveOpen, pending(p) || ph.deliveredRow != nil {
            return .begin(.remRemove(decidedConsumed: false, stop: true, nse: false, delivered: true, andThen: nil), "13.7.queueClosesStop")
        }
        if let id = ph.stopEndOpen.first(where: { id in ph.cards.contains { $0.id == id } }) {
            return .begin(.cardEnd(id, stop: true), "13.7.queueClosesStop")
        }
        let f = fold(p, cfg)
        // A leave the account made (on any phone) is a chat cut on this phone (G11).
        if ph.account == .r, f.leaves > ph.leavesCut { return .leaveCut }
        // A tap is drained (validated) only after a queue read to the head that began after it.
        if let head = ph.journal.first {
            if case .tap = head.kind, !ph.readSinceTap, server.accepted, ph.account == .r {
                // waits for the read; the rest of the queue goes on
            } else {
                return .drain
            }
        }
        // A ring that came after the sign-out finished (R1 ordering (1)) leaves R's row: Plain
        // removes rows of accounts not signed in.
        if ph.account != .r, ph.deliveredRow != nil { return .begin(.rowRemove, "signOut.rowRemoved") }
        if f.held, ph.actions.contains(where: \.unread) { return .promote }
        if let w = reminderWork(p, cfg) { return w }
        if let w = cardWork(p, cfg) { return w }
        return nil
    }

    /// The delivered reminder row goes (§13.3 "Delivered rows"): at Hide (its words), when `Wants`
    /// stops holding, at settle, and when a late extension makes its "Now" wrong.
    func rowUnwanted(_ p: Int, _ cfg: Config) -> Bool {
        let ph = phones[p]
        guard let row = ph.deliveredRow else { return false }
        if ph.hidden && row == .full { return true }
        if ph.chatOpened { return true }
        if !wants(p, cfg) || !beforeSettle(p, cfg) { return true }
        return fold(p, cfg).end > ph.deliveredEnd
    }

    func reminderWork(_ p: Int, _ cfg: Config) -> Work? {
        let ph = phones[p]
        guard ph.account == .r else { return nil }
        let f = fold(p, cfg)
        let n = now(p)
        let remove = { (decided: Bool, nse: Bool, delivered: Bool, rule: String) -> Work in
            .begin(.remRemove(decidedConsumed: decided, stop: false, nse: nse, delivered: delivered, andThen: nil), rule)
        }
        if let req = ph.request, !ph.removalInFlight {
            if ph.nseMark { return remove(false, true, false, "13.3.nseMarkRemoves") }
            if ph.stopMark { return remove(false, false, true, "13.3.stopMarkRemoves") }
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
        if rowUnwanted(p, cfg) { return .begin(.rowRemove, "13.3.rowRemoved") }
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
        // The stale date follows Plain's server-to-wall offset (a hand-set clock, a new sample).
        for c in mine where !c.content.z {
            if let s = staleWallFor(p, c.content.e), s != c.staleWall { return .update(c.id) }
        }
        return nil
    }

    // MARK: Enabled events

    func blocksTick(_ cfg: Config) -> Bool {
        for p in phones.indices {
            let ph = phones[p]
            if let r = ph.request, server.now >= r.fire { return true }
            if instantWork(p, cfg) { return true }
            // The NSE's second removal is instant once the lock is free.
            if ph.nseWaiting && ph.lock == nil { return true }
        }
        if cfg.senderPhone, senderHasWork(cfg) { return true }
        if cfg.senderPhone, let r = sender.request, server.now >= r.fire { return true }
        return false
    }

    func allowed(_ e: Ev, _ cfg: Config) -> Bool {
        guard cfg.families.contains(e.family) else { return false }
        if e.counted && Int(used[e.family.rawValue]) >= cfg.budget.limit(e.family) { return false }
        return true
    }

    func enabled(_ cfg: Config) -> [Ev] {
        // iOS fires a request at its moment, before anything else at that moment.
        var dueFires = phones.indices.compactMap { p -> Ev? in
            guard let r = phones[p].request, server.now >= r.fire else { return nil }
            return .fire(p)
        }
        if cfg.senderPhone, let r = sender.request, server.now >= r.fire { dueFires.append(.sFire) }
        if !dueFires.isEmpty { return dueFires }
        var out: [Ev] = []
        func add(_ e: Ev) { if allowed(e, cfg) { out.append(e) } }
        if server.now < cfg.maxTime && !blocksTick(cfg) { add(.tick) }
        if server.log.count < 8 && server.accepted {
            if cfg.senderEvents.contains(.extend) { add(.extend) }
            if cfg.senderEvents.contains(.cancel) { add(.cancel) }
            if cfg.senderEvents.contains(.unsend) { add(.unsend) }
            if cfg.senderEvents.contains(.replace) { add(.replace) }
        }
        if cfg.tierB && !server.tornDown && server.accepted && cfg.senderEvents.contains(.deleted) { add(.senderDeleted) }
        if cfg.senderPhone && !server.accepted && !server.failed { add(.sendAccepted); add(.sendFailed) }
        if cfg.senderPhone { senderEvents(cfg, add) }
        if server.log.count < 8 && server.accepted {
            for m in cfg.memberEvents where m != .historyGap {
                let f = foldEvents(server.log, stored: (1 << UInt64(server.log.count)) - 1, cfg)
                switch m {
                case .leave: if f.member { add(.member(.leave, 0)) }
                case .rejoin: if !f.member { add(.member(.rejoin, 0)) }
                case .deleteConversation: if !f.deleted { add(.member(.deleteConversation, 0)) }
                case .historyGap: break
                }
            }
        }
        for p in phones.indices {
            let ph = phones[p]
            let full = p == 0 || cfg.phoneOneFull
            let alive = ph.app != .dead
            let running = runs(p)
            // Answering (both phones).
            if ph.unlocked {
                for v in cfg.tapValues { add(.tap(p, v)) }
                if ph.request != nil, cfg.tapValues.contains(.cant) { add(.crashAfterFirstRemoval(p)) }
            }
            if running, ph.sampled, ph.account == .r, ph.actions.contains(where: { $0.sent == .queued }) {
                add(.dispatch(p, true)); add(.dispatch(p, false))
            }
            if running, ph.account == .r, server.accepted {
                let all: UInt64 = (1 << UInt64(server.log.count)) - 1
                if ph.stored & all != all || !ph.readSinceTap {
                    add(.queueRead(p))
                    if cfg.individualDelivery && full {
                        for i in server.log.indices where ph.stored & (1 << UInt64(i)) == 0 { add(.deliver(p, i)) }
                    }
                }
            }
            if queueWork(p, cfg) != nil || (running && ph.op != nil && ph.lock == .queue) { add(.appStep(p)) }
            if ph.removalInFlight { add(.removalApplied(p)) }
            // A server-time sample is taken by Plain's own process.
            if !ph.sampled, running { add(.sample(p, 0)) }
            // The tap's fast path is part of the app (both phones).
            if running {
                if ph.fastOp != nil || ((stopWork(p) || ph.fastRedraw) && ph.lock == nil) { add(.fastStep(p)) }
                if ph.fastOp == nil, stopWork(p), ph.lock != nil, ph.lock != .fast { add(.fastDeadline(p)) }
            }
            // A call in flight may fail.
            if running, let o = ph.op, o.phase == 0, failable(o.kind) { add(.callFails(p)) }
            if running, let o = ph.fastOp, o.phase == 0, failable(o.kind) { add(.callFails(p)) }
            if !full { continue }
            if ph.sampled, running {
                add(.sample(p, ph.skew == 0 ? -1 : 0))
                if ph.skew != 2 { add(.sample(p, 2)) }
            }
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
            // iOS, the person, the process.
            if ph.request != nil { add(.dropRequest(p)) }
            for c in ph.cards { add(.swipe(p, c.id)) }
            if alive { add(.crash(p)) }
            if ph.app != .foreground { add(.launch(p)) }
            if ph.app == .foreground { add(.background(p)) }
            if ph.app == .running { add(.suspend(p)) }
            if ph.deliveredRow != nil, !ph.chatOpened, ph.unlocked { add(.chatOpen(p)) }
            if running, ph.account == .r, pending(p), server.accepted,
               ph.stored != (1 << UInt64(server.log.count)) - 1 { add(.readThenCrash(p)) }
            add(.reboot(p))
            if !ph.unlocked { add(.unlock(p)) }
            if ph.sampled { add(.wallJump(p, 2)) }
            // A history gap is something Plain's own sync finds: only a running process learns it.
            if cfg.memberEvents.contains(.historyGap), !ph.historyIncomplete, running { add(.member(.historyGap, p)) }
            add(.notifications(p, !ph.notifAuth))
            add(.liveActivities(p, !ph.laAuth))
            if ph.unlocked {
                add(ph.hidden ? .unhide(p) : .hide(p))
                if ph.account == .r && !ph.signOutOpen { add(.signOut(p)) }
                if ph.account == .none && !ph.signOutOpen { add(.signIn(p, .r)); add(.signIn(p, .other)) }
                add(ph.blocked ? .unblock(p) : .block(p))
                if !ph.muted { add(.mute(p)) }
            }
        }
        return out
    }

    func failable(_ k: Op.Kind) -> Bool {
        switch k {
        case .remAdd, .cardStart, .cardEnd, .redraw: true
        case .remRemove, .rowRemove: false
        }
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
        case .sendAccepted:
            server.accepted = true
            server.log[0].at = server.now
            if cfg.tierB {
                server.contents = [Content(e: server.now + cfg.duration, z: false, w: server.now, end: false)]
                server.startInFlight = [true, true]
                server.contentInFlight = [1, 1]
            }
            // The send's response reaches the sending process if it still runs.
            if senderRuns { sender.stored |= 1 }
            cov.hit("send.accepted")
        case .sendFailed:
            server.failed = true
            cov.hit("send.failed")
        case .member(let m, let p):
            if m == .leave || m == .deleteConversation { firstRemoval(p, cfg, &cov) }
            switch m {
            case .leave: server.log.append(SEvent(kind: .leave, at: server.now)); open(p)
            case .rejoin: server.log.append(SEvent(kind: .rejoin, at: server.now)); open(p)
            case .deleteConversation: server.log.append(SEvent(kind: .deleteThrough, at: server.now)); open(p)
            case .historyGap: phones[p].historyIncomplete = true
            }
            server.publish(cfg)
        case .deliver(let p, let i):
            phones[p].stored |= 1 << UInt64(i)
        case .queueRead(let p):
            phones[p].stored = (1 << UInt64(server.log.count)) - 1
            phones[p].readSinceTap = true
        case .deliverStart(let p):
            server.startInFlight[p] = false
            deliverStart(p, cfg, &cov)
        case .deliverContent(let p, let i):
            server.contentInFlight[p] &= ~(1 << UInt32(i))
            deliverContent(p, server.contents[i], &cov)
        case .tap(let p, let v):
            tap(p, v, cfg, &cov)
        case .crashAfterFirstRemoval(let p):
            // The first removal of a Can't (§13.7) landed; the process died before its record.
            submitRemoval(p)
            phones[p].deliveredRow = nil
            crash(p, cfg)
            cov.hit("13.7.firstRemovalThenCrash")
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
            submitRemoval(p)
            phones[p].nseWaiting = false
            cov.hit("nse.lock")
        case .nseDeadline(let p):
            submitRemoval(p)
            phones[p].nseWaiting = false
            cov.hit("nse.deadline")
        case .dispatch(let p, let accepted):
            dispatch(p, accepted, cfg, &cov)
        case .fire(let p):
            fire(p, cfg, &cov)
        case .swipe(let p, let id):
            phones[p].cards.removeAll { $0.id == id }
        case .dropRequest(let p):
            phones[p].request = nil
        case .crash(let p):
            crash(p, cfg)
        case .launch(let p):
            open(p)
        case .background(let p):
            // Plain holds a background assertion until its pass ends; then it is suspended.
            phones[p].app = .running
        case .suspend(let p):
            if addUnchecked(p, cfg) { phones[p].orphaned = true }
            if phones[p].hidden, cardsOfR(p).contains(where: { $0.drawn.words == .full }) { phones[p].hideResidual = true }
            phones[p].app = .suspended
            cov.hit("app.suspended")
        case .removalApplied(let p):
            phones[p].request = nil
            phones[p].removalInFlight = false
            cov.hit("ios.removalApplied")
        case .chatOpen(let p):
            phones[p].chatOpened = true
            open(p)
            cov.hit("chat.open")
        case .readThenCrash(let p):
            // R1 ordering (3): the read stored a change that ends Wants; the process died before
            // its lock-free removal.
            phones[p].stored = (1 << UInt64(server.log.count)) - 1
            if fold(p, cfg).held, !wants(p, cfg) { phones[p].orphaned = true }
            crash(p, cfg)
            cov.hit("R1.readThenCrash")
        case .callFails(let p):
            if var o = phones[p].op, o.phase == 0 {
                o.failed = true; o.phase = 1; phones[p].op = o
            } else if var o = phones[p].fastOp, o.phase == 0 {
                o.failed = true; o.phase = 1; phones[p].fastOp = o
            }
            cov.hit("call.failed")
        case .reboot(let p):
            if phones[p].nseWaiting && phones[p].request != nil { phones[p].orphaned = true }
            crash(p, cfg)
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
        case .notifications(let p, let on):
            phones[p].notifAuth = on
        case .liveActivities(let p, let on):
            phones[p].laAuth = on
            // Turning Live Activities off ends this app's live cards (the system's end, not gone).
            if !on { phones[p].cards = []; cov.hit("la.off") }
        case .hide(let p):
            // Hide acts at once, like a stop (§13.9): the request with words is removed without
            // the lock (the pass adds it again redacted), a delivered row with words goes, the
            // record is rewritten redacted before anything else, and the cards are redrawn.
            phones[p].hidden = true
            if let r = phones[p].request, !r.redacted, pending(p) {
                let fired = firedEvidence(p)
                submitRemoval(p)
                if phones[p].rem == .armed { phones[p].rem = fired ? .consumed : .none }
            }
            if phones[p].deliveredRow == .full { phones[p].deliveredRow = nil }
            if phones[p].record != nil { writeRecord(p, cfg) }
            if !cardsOfR(p).isEmpty { phones[p].fastRedraw = true }
            open(p)
            cov.hit("hide.atOnce")
        case .unhide(let p):
            phones[p].hidden = false; open(p)
        case .signOut(let p):
            for i in phones[p].tapLog.indices { phones[p].tapLog[i].signOutAfter = true }
            firstRemoval(p, cfg, &cov)
            phones[p].signOutOpen = true; open(p)
        case .signIn(let p, let a):
            phones[p].account = a; open(p)
        case .block(let p):
            firstRemoval(p, cfg, &cov)
            phones[p].blockedEver = true
            phones[p].blocked = true
            open(p)
            phones[p].journal.append(Entry(lc: phones[p].nextLc, kind: .cut))
            phones[p].nextLc += 1
        case .unblock(let p):
            phones[p].blocked = false; open(p)
        case .mute(let p):
            phones[p].muted = true; open(p)
        case .sStep: senderStep(cfg, &cov)
        case .sFire: senderFire(cfg, &cov)
        case .sCrash: sender.app = .dead; sender.op = nil
        case .sLaunch: sender.app = .foreground
        case .sRead: if server.accepted { sender.stored = (1 << UInt64(server.log.count)) - 1 }
        case .settled:
            break
        }
        // A removal never waits for the effect lock (§13.9): whenever a running Plain sees `Wants`
        // end (a read, a gap, a person's action, a stop), it removes at once. Adds check `Wants` and
        // the marks again after their call, so this cannot race an add.
        for p in phones.indices where runs(p) && pending(p) && phones[p].account == .r {
            if phones[p].stopMark || phones[p].nseMark || (fold(p, cfg).held && !wants(p, cfg)) {
                firstRemoval(p, cfg, &cov)
                if phones[p].nseMark, phones[p].rem == .none { phones[p].rem = .consumed }
            }
        }
        // Ghost: R4 ends once no card draws the words of a hidden message.
        for p in phones.indices where phones[p].hideResidual {
            if !(phones[p].hidden && cardsOfR(p).contains(where: { $0.drawn.words == .full })) { phones[p].hideResidual = false }
        }
        // Ghost: an orphaned removal ends when its request is gone or Plain runs again (a running
        // process does an owed removal before time moves: `blocksTick`).
        for p in phones.indices where phones[p].orphaned {
            if phones[p].request == nil || runs(p) { phones[p].orphaned = false }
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

    /// A person's action on this phone that ends `Wants` (sign-out, block, leave, Delete
    /// Conversation) removes the reminder first, before its record and without the effect lock,
    /// like a Can't (§13.9): a stalled call never holds it back. Recorded as Plain's own removal.
    mutating func firstRemoval(_ p: Int, _ cfg: Config, _ cov: inout Coverage) {
        guard pending(p) || phones[p].deliveredRow != nil else { return }
        let fired = firedEvidence(p)
        submitRemoval(p)
        phones[p].deliveredRow = nil
        if phones[p].rem == .armed { phones[p].rem = fired ? .consumed : .none }
        cov.hit("13.9.firstRemoval")
    }

    /// A process start: the first pass redraws every live card once (§13.4 row 4).
    mutating func wake(_ p: Int) {
        if phones[p].app == .dead { phones[p].redrawPending = phones[p].cards.map(\.id) }
        if phones[p].app != .foreground { phones[p].app = .running }
    }

    /// The person opens Plain (or acts in its interface): a launch if it was not running.
    mutating func open(_ p: Int) {
        wake(p)
        phones[p].app = .foreground
    }

    /// iOS takes a removal asynchronously (Apple: it removes on a secondary thread): submitted
    /// now, applied by `removalApplied`; a fire in between is R1 ordering (1).
    mutating func submitRemoval(_ p: Int) {
        if phones[p].request != nil { phones[p].removalInFlight = true }
    }

    mutating func crash(_ p: Int, _ cfg: Config) {
        // An add that landed unchecked dies with the process: residual R1 ordering (2) (§13.9).
        if addUnchecked(p, cfg) { phones[p].orphaned = true }
        // The Hide's card redraws die with it: residual R4 (§13.9).
        if phones[p].hidden, cardsOfR(p).contains(where: { $0.drawn.words == .full }) { phones[p].hideResidual = true }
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
        // The server's stale date is the end itself (absolute time).
        phones[p].cards.append(Card(id: id, pushed: true, a: .r, content: content, stamp: content.w, drawn: render(p),
                                    staleWall: content.e, wallAtWrite: 0, missedContent: missed))
        // A push-to-start wakes Plain in the background for a moment (§9.1 prototype).
        wake(p)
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
                phones[p].cards[i].staleWall = c.e
                phones[p].cards[i].wallAtWrite = 0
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
        phones[p].readSinceTap = false
        phones[p].tapLog.append(TapRecord(lc: lc, value: v, moment: n, at: server.now, acct: phones[p].account,
                                          blocked: phones[p].blocked, gap: phones[p].historyIncomplete))
        if v == .cant {
            // The stop's first removal comes before anything else, without the lock (§13.7): a
            // process killed after it has removed the reminder; one killed before it never took
            // the tap. The second removal, under the lock, catches an add that was in flight.
            if pending(p) || phones[p].deliveredRow != nil {
                let fired = firedEvidence(p)
                submitRemoval(p)
                phones[p].deliveredRow = nil
                if phones[p].rem == .armed { phones[p].rem = fired ? .consumed : .none }
                cov.hit("13.7.firstRemoval")
            }
            phones[p].stopLc = lc
            phones[p].stopMark = true
            phones[p].stopRemoveOpen = true
            phones[p].stopEndOpen = phones[p].cards.filter { $0.a == .r }.map(\.id)
            cov.hit("13.7.stop")
        }
        phones[p].journal.append(Entry(lc: lc, kind: .tap(v, moment: n, postEnd: postEnd, unread: !f.held)))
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
        if ph.stopRemoveOpen, pending(p) || ph.deliveredRow != nil {
            begin(p, .remRemove(decidedConsumed: false, stop: true, nse: false, delivered: true, andThen: nil), holder: .fast, cfg, &cov)
            return
        }
        if let id = ph.stopEndOpen.first(where: { id in ph.cards.contains { $0.id == id } }) {
            begin(p, .cardEnd(id, stop: true), holder: .fast, cfg, &cov)
            return
        }
        if ph.fastRedraw {
            // The tap's (or Hide's) redraw waits for the effect lock, then redraws each card of
            // (a, c), one call each: a call can stall, fail or die like any other.
            if let c = cardsOfR(p).first(where: { $0.drawn != render(p) && !ph.redrawPending.contains($0.id) }) {
                let stamp = c.pushed ? c.stamp : c.content.w
                begin(p, .redraw(id: c.id, content: c.content, stamp: stamp, staleWall: c.staleWall, wall: ph.wallOffset),
                      holder: .fast, cfg, &cov)
                cov.hit("13.7.tapRedraw")
            } else {
                phones[p].fastRedraw = false
            }
        }
    }

    /// The stop's fast path at its deadline: the effect lock is held by a stalled call, so the
    /// stop removes and ends without it (§13.7). An add in flight checks the stop mark after its
    /// call (§13.3), and a newer In's pass adds again, so acting without the lock is safe.
    mutating func stopWithoutLock(_ p: Int, _ cov: inout Coverage) {
        if phones[p].stopRemoveOpen {
            let evidence = firedEvidence(p)
            submitRemoval(p)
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
        // Before the first unlock the App Group is unreadable (class C, §13.3): the NSE shows the
        // generic row and removes nothing (stated R2).
        guard ph.unlocked else {
            cov.hit("nse.lockedNoRemoval")
            return
        }
        guard ph.account == .r, let v = ph.verificationEnd, server.log[i].at < v else {
            cov.hit("nse.noRecordNoRemoval")
            return
        }
        // First removal (no lock), then the mark, then the second removal under the lock.
        if pending(p) { submitRemoval(p); cov.hit("nse.firstRemoval") }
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
            phones[p].refused.append(a.lc)
            cov.hit("outbox.refused")
            return
        }
        server.log.append(SEvent(kind: .answer(a.value, phone: p, lc: a.lc), at: server.now))
        phones[p].actions[i].sent = .sent(server.log.count - 1)
        server.publish(cfg)
    }

    // MARK: iOS fires

    mutating func fire(_ p: Int, _ cfg: Config, _ cov: inout Coverage) {
        guard let r = phones[p].request else { return }
        let ph = phones[p]
        phones[p].request = nil
        phones[p].removalInFlight = false
        phones[p].chatOpened = false
        phones[p].op?.sawFire = true
        phones[p].fastOp?.sawFire = true
        guard ph.notifAuth else { cov.hit("fire.silentNotificationsOff"); return }
        let serverFold = foldEvents(server.log, stored: (1 << UInt64(server.log.count)) - 1, cfg)
        let known = ph.stopMark || ph.nseMark || (fold(p, cfg).held && !wants(p, cfg))
        // Rings with a witness of a stated ordering (§13.9) are counted apart; nothing else is
        // exempt.
        if ph.removalInFlight {
            phones[p].lateRemovalRings += 1
        } else if ph.orphaned {
            phones[p].orphanRings += 1
        } else if r.redacted == false && ph.hidden {
            phones[p].badRing = "rang with the words of a hidden message"
        } else if known {
            phones[p].badRing = "rang after a stop, an NSE mark, or a change this phone had processed"
        } else if serverFold.state != .running || serverFold.end != (ph.verificationEnd ?? serverFold.end) || !serverFold.member || serverFold.deleted {
            phones[p].unknownChangeRings += 1
        }
        if ph.rings >= 1, !ph.removalInFlight, !ph.orphaned { phones[p].badRing = "rang twice" }
        // Never past the late grace, on this phone's own clock (§13.3 step 4, G3).
        if let n = now(p), n > fold(p, cfg).end + cfg.grace, !ph.removalInFlight, !ph.orphaned {
            phones[p].badRing = "rang past the late grace"
        }
        phones[p].rings += 1
        phones[p].deliveredRow = r.redacted ? .redacted : .full
        phones[p].deliveredEnd = ph.verificationEnd ?? fold(p, cfg).end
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
            // An unread action is validated when its countdown is read (§13.2): one that answers
            // nothing (void, cancelled, not answerable) is ignored, and a stop it made is cleared.
            let valid = answerable(p, cfg)
            for i in phones[p].actions.indices where phones[p].actions[i].unread {
                phones[p].actions[i].unread = false
                if !valid {
                    phones[p].actions[i].sent = .ignored
                    if phones[p].stopLc == phones[p].actions[i].lc {
                        phones[p].stopLc = nil
                        phones[p].stopMark = false
                        phones[p].stopRemoveOpen = false
                        phones[p].stopEndOpen = []
                        cov.hit("13.2.unreadStopCleared")
                    }
                    cov.hit("13.2.unreadIgnored")
                }
            }
            cov.hit("13.2.promote")
        case .leaveCut:
            phones[p].leavesCut += 1
            phones[p].journal.append(Entry(lc: phones[p].nextLc, kind: .cut))
            phones[p].nextLc += 1
            cov.hit("G11.leaveCut")
        case .writeRecord:
            writeRecord(p, cfg)
        case .deleteRecord:
            phones[p].record = nil
        case .update(let id):
            phones[p].redrawPending.removeAll { $0 == id }
            guard let c = phones[p].cards.first(where: { $0.id == id }) else { return }
            let f = fold(p, cfg)
            var content = c.content
            if !c.pushed {
                content.e = f.end
                content.z = now(p).map { $0 >= f.end } ?? c.content.z
            }
            let stale = staleWallFor(p, content.e) ?? c.staleWall
            let stamp = c.pushed ? c.stamp : c.content.w
            begin(p, .redraw(id: id, content: content, stamp: stamp, staleWall: stale, wall: phones[p].wallOffset),
                  holder: .queue, cfg, &cov)
        }
    }

    mutating func drain(_ p: Int, _ cfg: Config, _ cov: inout Coverage) {
        let e = phones[p].journal.removeFirst()
        switch e.kind {
        case .cut:
            phones[p].cutLc = e.lc
            cov.hit("G11.cut")
        case .tap(let v, let moment, _, let unread):
            let f = fold(p, cfg)
            // "A plain reaction after the end" is decided here, after the read to the head, from
            // the tap's own moment: the fold at the tap may have missed a +5.
            let postEnd = v == .none && f.held && f.state == .running && (moment.map { $0 >= f.end } ?? false)
            var a = Action(lc: e.lc, value: v, moment: moment)
            if !signedInR(p) {
                a.sent = .ignored
            } else {
                if unread && !f.held {
                    a.unread = true
                } else if postEnd {
                    a.postEnd = true
                } else {
                    // Judged at the tap's own moment, against a fold read to the head after the
                    // tap (§13.2), never at the drain's time or against a fold missing a +5.
                    let answers = answerable(p, cfg)
                    let valid = answers && (moment.map { $0 < f.end } ?? true)
                    if !valid {
                        a.sent = .ignored
                        cov.hit("13.7.ignored")
                        // A Can't that answers nothing (void, not answerable) leaves no stop; one
                        // that is only late keeps it (§13.7, "Every tap is settled").
                        if !answers, phones[p].stopLc == e.lc {
                            phones[p].stopLc = nil
                            phones[p].stopMark = false
                            phones[p].stopRemoveOpen = false
                            phones[p].stopEndOpen = []
                            cov.hit("13.7.ignoredStopCleared")
                        }
                    }
                }
                // A newer In or Late lifts an older local stop when it is validated as an answer,
                // or when it is unread (§13.7): an unread action is promoted later and never
                // validated again, and it is this person's latest intent in local order. An In
                // that answers nothing (ignored) never lifts a stop.
                if v.isInOrLate, a.sent != .ignored, let s = phones[p].stopLc, e.lc > s {
                    phones[p].stopLc = nil
                    phones[p].stopMark = false
                    phones[p].stopRemoveOpen = false
                    phones[p].stopEndOpen = []
                    cov.hit(unread ? "13.7.stopClearedUnread" : "13.7.stopCleared")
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
        case .redraw, .rowRemove:
            break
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
                // iOS applies calls in order: a removal submitted earlier lands first.
                if phones[p].removalInFlight { phones[p].request = nil; phones[p].removalInFlight = false }
                // The interval is computed from Plain's clock right before the call, never at the
                // intent: a stalled pass never adds a request that rings late (§13.3 step 4). At or
                // past the end only the late grace adds, for the next moment, within the grace.
                var at: Int?
                if let n = now(p) {
                    if n < f.end { at = server.now + (f.end - n) }
                    else if n + 1 < f.end + cfg.grace { at = server.now + 1 }
                }
                _ = fire
                if !phones[p].notifAuth {
                    o.failed = true
                } else if let at {
                    // The words are read right before the call too: a Hide during a stalled pass
                    // is never undone by an add that captured the words earlier.
                    phones[p].request = Request(fire: at, redacted: redacted || phones[p].hidden)
                    phones[p].remFire = at
                } else {
                    o.failed = true
                    cov.hit("13.3.addTooLate")
                }
            case .remRemove(_, _, _, let delivered, _):
                o.sawFire = o.sawFire || firedEvidence(p)
                submitRemoval(p)
                if delivered { phones[p].deliveredRow = nil }
            case .rowRemove:
                phones[p].deliveredRow = nil
            case .cardEnd(let id, _):
                phones[p].cards.removeAll { $0.id == id }
            case .cardStart(let id, let w):
                if !phones[p].laAuth {
                    o.failed = true
                } else {
                    let stale = staleWallFor(p, f.end) ?? f.end
                    let card = Card(id: id, pushed: false, a: .r,
                                    content: Content(e: f.end, z: false, w: w - 1, end: false),
                                    stamp: server.now + phones[p].wallOffset, drawn: render(p),
                                    staleWall: stale, wallAtWrite: phones[p].wallOffset)
                    phones[p].cards.append(card)
                    phones[p].nextCardId = id + 1
                }
            case .redraw(let id, let content, let stamp, let stale, let wall):
                if let i = phones[p].cards.firstIndex(where: { $0.id == id }) {
                    if stamp >= phones[p].cards[i].stamp {
                        var c = phones[p].cards[i]
                        if !c.pushed, c.content.e != content.e || c.content.z != content.z { cov.hit("13.4#5") }
                        c.content.e = content.e
                        c.content.z = content.z
                        c.staleWall = stale
                        c.wallAtWrite = wall
                        // The view reads the App Group record as it is when the update lands.
                        c.drawn = render(p)
                        phones[p].cards[i] = c
                        cov.hit("13.4#4")
                    } else {
                        cov.hit("redraw.overtaken")
                    }
                }
            }
            o.phase = 1
        } else {
            done = true
            switch o.kind {
            case .remAdd:
                if pending(p) {
                    if phones[p].everArmed { cov.hit("13.3#7") }
                    phones[p].rem = .armed
                    phones[p].everArmed = true
                    cov.hit("13.3#1")
                } else if o.failed {
                    // A failed add (an error, notifications off): nothing pending, nothing fired.
                    phones[p].rem = .none
                    cov.hit("13.3.addFailed")
                } else {
                    // Gone at the read-back: it fired, or Plain's own lock-free removal took it.
                    phones[p].rem = o.sawFire || firedEvidence(p) ? .consumed : .none
                }
                if phones[p].nseMark, pending(p) {
                    submitRemoval(p)
                    phones[p].rem = .consumed
                    cov.hit("13.3.nseMarkAfterAdd")
                }
                if phones[p].stopMark, pending(p) {
                    submitRemoval(p)
                    phones[p].rem = o.sawFire ? .consumed : .none
                    cov.hit("13.3.stopMarkAfterAdd")
                }
                // G8: a reminder that rang while the add was out (a delivered row read back) is
                // never added again.
                if pending(p), phones[p].deliveredRow != nil {
                    submitRemoval(p)
                    phones[p].rem = .consumed
                    cov.hit("13.3.rangDuringAdd")
                }
                // Whatever ended Wants while the call was out (a sign-out, a block, a leave) is
                // checked after it too, like the marks.
                if pending(p), phones[p].signOutOpen || !wants(p, cfg) {
                    submitRemoval(p)
                    phones[p].rem = o.sawFire ? .consumed : .none
                    cov.hit("13.3.wantsEndedAfterAdd")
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
            case .rowRemove:
                cov.hit("13.3.rowRemoved")
            case .cardEnd(let id, let stop):
                if o.failed {
                    cov.hit("card.endFailed")
                } else {
                    phones[p].ending.removeAll { $0 == id }
                    phones[p].seen.removeAll { $0 == id }
                    if stop { phones[p].stopEndOpen.removeAll { $0 == id } }
                    cov.hit(stop ? "13.7.stopEnd" : "card.ended")
                }
            case .cardStart(let id, let w):
                if o.failed { cov.hit("13.4.startFailed") }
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
            case .redraw(let id, _, _, _, _):
                // A failed redraw is retried by the next pass (the card keeps what it drew).
                if o.failed {
                    if !phones[p].redrawPending.contains(id) { phones[p].redrawPending.append(id) }
                    cov.hit("redraw.failed")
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

    // MARK: S's phone (Config.senderPhone)

    var senderRuns: Bool { sender.app != .dead && sender.app != .suspended }

    func senderEvents(_ cfg: Config, _ add: (Ev) -> Void) {
        if senderHasWork(cfg) { add(.sStep) }
        if sender.app != .dead { add(.sCrash) } else { add(.sLaunch) }
        if senderRuns, server.accepted, sender.stored != (1 << UInt64(server.log.count)) - 1 { add(.sRead) }
    }

    func senderHasWork(_ cfg: Config) -> Bool {
        senderRuns && (senderWork(cfg) != nil || senderCardWork(cfg) != nil)
    }

    /// The sender's next work (§13.3 sender rows, §13.4 provisional card, P1): instant, one call.
    func senderWork(_ cfg: Config) -> SenderOp? {
        guard senderRuns else { return nil }
        let f = senderFold(cfg)
        let n = server.now
        if let r = sender.request {
            if !senderWants(cfg) || n >= f.end + cfg.grace { return .remove(replaceWith: nil) }
            if r.fire != f.end || r.names != senderNames(cfg) {
                if n < f.end { return .remove(replaceWith: SenderRequest(fire: f.end, names: senderNames(cfg))) }
            }
            return nil
        }
        if sender.rem == .none, senderWants(cfg), n < f.end, f.end - n >= cfg.minLeadReminder {
            return .add(fire: f.end, names: senderNames(cfg))
        }
        return nil
    }

    /// S's card work, separate from its reminder (both instant).
    func senderCardWork(_ cfg: Config) -> SenderCard?? {
        guard senderRuns else { return nil }
        let f = senderFold(cfg)
        let n = server.now
        let knowsAccepted = sender.stored & 1 != 0
        guard let c = sender.card else {
            // A provisional card that ran out before the accept: the accepted countdown starts one.
            if knowsAccepted, senderWants(cfg), sender.app == .foreground, n < f.end, f.end - n >= cfg.minLeadCard {
                return .some(SenderCard(e: f.end, provisional: false, faces: senderNames(cfg)))
            }
            return nil
        }
        if c.provisional {
            if server.failed || (!knowsAccepted && n >= c.e) { return .some(nil) }
            if knowsAccepted { return .some(SenderCard(e: f.end, provisional: false, faces: senderNames(cfg))) }
            return nil
        }
        if !senderWants(cfg) || n >= f.end + cfg.settleAfter { return .some(nil) }
        if c.e != f.end || c.faces != senderNames(cfg) {
            return .some(SenderCard(e: f.end, provisional: false, faces: senderNames(cfg)))
        }
        return nil
    }

    func senderFold(_ cfg: Config) -> Fold { foldEvents(server.log, stored: sender.stored, cfg) }

    /// S's Wants: its own countdown, accepted, running; no answer needed (§13.6).
    func senderWants(_ cfg: Config) -> Bool {
        let f = senderFold(cfg)
        return f.held && f.state == .running && !f.void
    }

    func senderNames(_ cfg: Config) -> Ans {
        let a = senderFold(cfg).answer
        return a.isInOrLate ? a : .none
    }

    mutating func senderStep(_ cfg: Config, _ cov: inout Coverage) {
        if let c = senderCardWork(cfg) {
            cov.hit(c == nil ? "sender.cardEnded" : sender.card == nil ? "sender.cardStarted" : "sender.cardRetimed")
            sender.card = c
            return
        }
        guard let w = senderWork(cfg) else { return }
        switch w {
        case .add(let fire, let names):
            sender.request = SenderRequest(fire: fire, names: names)
            sender.rem = .armed
            cov.hit("sender.add")
        case .remove(let r):
            sender.request = nil
            sender.rem = .none
            if let r {
                sender.request = r
                sender.rem = .armed
                cov.hit("sender.replace")
            } else {
                cov.hit("sender.remove")
            }
        }
    }

    mutating func senderFire(_ cfg: Config, _ cov: inout Coverage) {
        guard let r = sender.request else { return }
        if senderRuns && !senderWants(cfg) { sender.badRing = "S rang for a change it had processed" }
        if sender.rings >= 1 { sender.badRing = "S rang twice" }
        sender.rings += 1
        sender.request = nil
        sender.rem = .consumed
        sender.deliveredNames = r.names
        cov.hit("sender.fire")
    }
}

extension Server {
    /// The publisher (§13.5): publishes the row's current state; a new content takes a new stamp,
    /// strictly above the last; an end, once published, is final.
    mutating func publish(_ cfg: Config) {
        guard cfg.tierB, accepted, let last = contents.last, !last.end else { return }
        let all: UInt64 = (1 << UInt64(log.count)) - 1
        let f = foldEvents(log, stored: all, cfg)
        if f.state == .running, now >= f.end { zeroFor = f.end }
        let settled = now >= f.end + cfg.settleAfter
        // Only countdown-wide facts end the shared channel; R leaving or deleting the conversation
        // is target-only (§13.5) and ends only R's own cards, on R's phones.
        let isEnd = tornDown || f.state != .running || settled
        let z = zeroFor == f.end
        guard f.end != last.e || z != last.z || isEnd != last.end else { return }
        contents.append(Content(e: f.end, z: z, w: max(now, last.w + 1), end: isEnd))
        let bit = UInt32(1) << UInt32(contents.count - 1)
        for p in contentInFlight.indices { contentInFlight[p] |= bit }
    }
}
