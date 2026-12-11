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

    /// An op whose callback arrived and whose result (for an add: the second check) has not run.
    func callbackPending(_ p: Int, add: Bool) -> Bool {
        for o in [phones[p].op, phones[p].fastOp] {
            guard let o, o.phase == 2 else { continue }
            if add, case .remAdd = o.kind { return true }
            if !add, case .cardStart = o.kind { return true }
        }
        return false
    }

    /// Work a running process does at once (its own computation takes no time): unstarted queue
    /// work, making a call, a step whose callback arrived, a removal (removals need no time and
    /// never stall, G2), the tap's fast path with the lock free. Only a call waiting for the
    /// system (phase 1) lets time move.
    func instantWork(_ p: Int, _ cfg: Config) -> Bool {
        let ph = phones[p]
        guard runs(p) else { return false }
        if let o = ph.op, o.phase != 1 { return true }
        if let o = ph.fastOp, o.phase != 1 { return true }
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
        // A request with a removal submitted is not pending: the removal ran (it reaches iOS
        // asynchronously, within moments).
        let isPending = pending(p)
        switch ph.rem {
        case .arming:
            if isPending { ph.rem = .armed } else { ph.rem = firedEvidence(p) ? .consumed : .none }
        case .removing(let decided):
            // The final fact first (G13): a request still pending means the removal never ran;
            // the pass decides again.
            if isPending { ph.rem = .armed }
            else if decided { ph.rem = .consumed }
            else { ph.rem = firedEvidence(p) || ph.nseMark ? .consumed : .none }
        case .armed:
            if ph.request == nil { ph.rem = .consumed }
        case .none:
            if isPending, let r = ph.request { ph.rem = .armed; ph.remFire = r.fire; ph.remRedacted = r.redacted }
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
        // Gone is per countdown: another countdown's card (the stray) never makes this one gone.
        if ph.seen.contains(where: { id in id != World.strayId && !liveIds.contains(id) && !ph.ending.contains(id) }) {
            ph.goneBoot = ph.boot
            ph.seen.removeAll { !liveIds.contains($0) }
        }
        for id in liveIds where !ph.seen.contains(id) {
            ph.seen.append(id)
            if let i = ph.cards.firstIndex(where: { $0.id == id }), ph.cards[i].seenLc == nil { ph.cards[i].seenLc = ph.nextLc }
        }
        if ph.startIntent != nil { ph.startIntent = nil }
        return ph
    }

    // MARK: The queue's next work

    func queueWork(_ p: Int, _ cfg: Config) -> Work? {
        let ph = phones[p]
        guard runs(p), ph.op == nil, ph.lock == nil else { return nil }
        // Intake first (round 6): taps that wait for a card start are taken before the queue's
        // next work, so nothing the queue records (a reconcile of the reminder) overtakes them.
        guard ph.waiting.isEmpty else { return nil }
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
        // A ring that came after the sign-out finished (R1 ordering (1)) leaves R's row, and an add
        // iOS applied after the sign-out (its process died first) leaves R's request: Plain
        // removes both for accounts not signed in.
        if ph.account != .r, ph.deliveredRow != nil { return .begin(.rowRemove, "signOut.rowRemoved") }
        if ph.account != .r, pending(p) {
            return .begin(.remRemove(decidedConsumed: false, stop: false, nse: false, delivered: false, andThen: nil), "signOut.lateAddRemoved")
        }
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
        if ph.rowAnsweredNothing { return true }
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
        // The delivered row goes by its own rule first, whatever is pending (§13.3 "Delivered rows").
        if rowUnwanted(p, cfg) { return .begin(.rowRemove, "13.3.rowRemoved") }
        if let req = ph.request, pending(p) {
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
            if !due(p) || fv < f.end, fv != f.end || req.redacted != ph.hidden {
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
        for c in ph.cards where c.a != ph.account || ph.account != .r || (c.a == .r && !c.stray && ph.stopMark) {
            return .begin(.cardEnd(c.id, stop: false), "13.4#8a")
        }
        // Row 8: an unmatched pushed card (another key, or this key not held) is kept until a queue
        // read that began after Plain first saw it has reached the head; then Plain ends it.
        for c in ph.cards where c.pushed && c.readSince && (c.stray || !f.held) {
            return .begin(.cardEnd(c.id, stop: false), "13.4#8end")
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
        for c in mine where c.drawn != renderCard(p, staleWall: c.staleWall) || ph.redrawPending.contains(c.id) {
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
            // The NSE's steps take no time, and it waits for the lock only until its deadline
            // (well under a second).
            if ph.nse != nil { return true }
            // A removal reaches iOS within one tick ("milliseconds", §13.9 R1 (1)), unless a call
            // made before it is still stalled (then it follows that call at once).
            if ph.nCalls.contains(where: { $0.at < server.now }) { return true }
            // Round 7: the same for ActivityKit (a start, an update, an end): the oldest call lands
            // within one tick of being made, so nothing waits behind a stalled call longer.
            if let a = ph.aCallsAt.first, a < server.now { return true }
            // Design (b): a tap that waited for a start is taken as soon as the start has landed.
            if runs(p), !ph.waiting.isEmpty { return true }
            if let at = ph.nseRemovalAt, at < server.now { return true }
            // A button's queue read is bounded by `replyWait` (15 s, under a tick): it may run
            // across one tick boundary (round 8: across zero too), never across two (§13.7).
            if waitsForRead(p), let lc = ph.journal.first?.lc,
               let t = ph.tapLog.first(where: { $0.lc == lc }), t.at < server.now { return true }
            // R5 design (b): `Activity.request` is synchronous (the card exists when it returns),
            // so a start in flight lands, or fails, before time moves.
            if cfg.cantWaitsForStarts, ph.aCalls.contains(where: { if case .start = $0 { true } else { false } }) { return true }
        }
        if cfg.senderPhone, senderHasWork(cfg) { return true }
        if cfg.senderPhone, let r = sender.request, server.now >= r.fire { return true }
        return false
    }

    /// A local card start is requested and has not landed (its intent before the call included).
    func startInFlight(_ p: Int) -> Bool {
        let ph = phones[p]
        if case .cardStart = ph.op?.kind { return true }
        if case .cardStart = ph.fastOp?.kind { return true }
        return ph.aCalls.contains { if case .start = $0 { true } else { false } }
    }

    /// A tap at the journal's head waits for a queue read to the head that began after it.
    func waitsForRead(_ p: Int) -> Bool {
        let ph = phones[p]
        guard runs(p), ph.account == .r, server.accepted, !ph.readSinceTap, let head = ph.journal.first else { return false }
        if case .tap = head.kind { return true }
        return false
    }

    /// S is a member of the chat now (the last of S's leaves and rejoins).
    func senderMember() -> Bool {
        var member = true
        for e in server.log {
            if e.kind == .senderLeave { member = false }
            if e.kind == .senderRejoin { member = true }
        }
        return member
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
        if cfg.senderPhone, server.accepted, server.log.count < 8 {
            let member = senderMember()
            if cfg.senderEvents.contains(.leave), member { add(.senderLeave) }
            if cfg.senderEvents.contains(.rejoin), !member { add(.senderRejoin) }
        }
        if cfg.senderPhone, cfg.senderEvents.contains(.blockR), !sender.blockedR { add(.sBlock) }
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
                // Round 9: an action on the delivered reminder's row (notification buttons: In,
                // Late, Can't).
                if ph.deliveredRow != nil { for v in cfg.tapValues where v != .none { add(.notifTap(p, v)) } }
                if ph.request != nil || ph.nCalls.contains(where: \.isAdd), cfg.tapValues.contains(.cant) { add(.crashAfterFirstRemoval(p)) }
            }
            // The outbox sends in order and holds an unread action until its countdown is read and
            // the action validated (§13.2): an answer to a countdown that turns out void never leaves.
            // One request at a time, in order (round 6: it stays in flight until its reply).
            if running, ph.sampled, ph.account == .r, !ph.actions.contains(where: { $0.sent == .inFlight }),
               let a = ph.actions.first(where: { $0.sent == .queued }), !a.unread {
                add(.dispatch(p))
            }
            // The server takes a request on the wire whatever the phone does meanwhile (killed,
            // signed out, past zero).
            if server.wire.contains(where: { $0.phone == p }) {
                add(.serverTake(p, accepted: true, replyLost: false))
                add(.serverTake(p, accepted: false, replyLost: false))
                add(.serverTake(p, accepted: true, replyLost: true))
                add(.serverTake(p, accepted: false, replyLost: true))
            }
            if running, ph.account == .r, server.accepted {
                let all: UInt64 = (1 << UInt64(server.log.count)) - 1
                if ph.readInFlight != nil {
                    add(.queueRead(p))
                } else if ph.stored & all != all || !ph.readSinceTap {
                    add(.readStart(p))
                    if cfg.individualDelivery && full {
                        for i in server.log.indices where ph.stored & (1 << UInt64(i)) == 0 { add(.deliver(p, i)) }
                    }
                }
            }
            if waitsForRead(p) { add(.readTimeout(p)) }
            if running, !ph.waiting.isEmpty, !startInFlight(p) { add(.takeTap(p)) }
            if queueWork(p, cfg) != nil || (running && ph.lock == .queue && ph.op.map { $0.phase != 1 } == true) {
                add(.appStep(p))
            }
            // The system applies Plain's calls, each queue in the order made, process alive or not.
            if !ph.nCalls.isEmpty { add(.nApply(p)) }
            if !ph.aCalls.isEmpty { add(.aApply(p)) }
            if ph.nseRemovalAt != nil { add(.nseApply(p)) }
            // A call in flight may fail (an add, a card start, update or end; never a removal).
            // `Activity.end` and `update` do not throw: only a start can fail.
            if case .start? = ph.aCalls.first { add(.callFails(p, true)) }
            if ph.nCalls.first?.isAdd == true { add(.callFails(p, false)) }
            // A server-time sample is taken by Plain's own process.
            if !ph.sampled, running { add(.sample(p, 0)) }
            // The tap's fast path is part of the app (both phones).
            if running {
                if let o = ph.fastOp {
                    if o.phase != 1 { add(.fastStep(p)) }
                } else if (stopWork(p) || ph.fastRedraw) && ph.lock == nil {
                    add(.fastStep(p))
                }
                if ph.fastOp == nil, stopWork(p), ph.lock != nil, ph.lock != .fast { add(.fastDeadline(p)) }
            }
            if !full { continue }
            if ph.sampled, running {
                add(.sample(p, ph.skew == 0 ? -1 : 0))
                if ph.skew != 2 { add(.sample(p, 2)) }
            }
            // Extensions: the NSE runs one step at a time and can be killed between any two.
            if let s = ph.nse {
                switch s {
                case .received, .marked: add(.nseStep(p))
                case .removed: if ph.lock == nil { add(.nseStep(p)) } else { add(.nseDeadline(p)) }
                }
                add(.nseKill(p))
            } else {
                for i in server.log.indices where ph.nseDone & (1 << UInt64(i)) == 0 {
                    switch server.log[i].kind {
                    case .cancel, .replace: add(.nsePush(p, i))
                    default: break
                    }
                }
            }
            // Pushes.
            if server.startInFlight[p] { add(.deliverStart(p)) }
            if server.strayInFlight[p] { add(.deliverStray(p)) }
            for i in server.contents.indices where server.contentInFlight[p] & (1 << UInt32(i)) != 0 {
                add(.deliverContent(p, i))
            }
            // iOS, the person, the process.
            if ph.request != nil { add(.dropRequest(p)) }
            // Round 9: the last 2 s before the fire moment (§13.3 "due") are a state of their own.
            if let r = ph.request, !r.dueOpen, r.fire == server.now + 1, !ph.removalInFlight { add(.dueWindow(p)) }
            for c in ph.cards { add(.swipe(p, c.id)) }
            if alive { add(.crash(p)) }
            if ph.app != .foreground { add(.launch(p)) }
            if ph.app == .foreground { add(.background(p)) }
            // Suspended when the assertion runs out: only while the pass waits for a call or is
            // done, never between two of its own instant steps.
            if ph.app == .running, !instantWork(p, cfg), ph.waiting.isEmpty { add(.suspend(p)) }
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
                server.contents = [Content(e: server.now + cfg.duration + cfg.serverEndDelta, z: false, w: server.now, end: false)]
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
            // Round 6: this phone's own leave, rejoin or Delete Conversation is stored here at once
            // (its own log entry, like S's own leave), so its pass never re-arms what it removed.
            if m != .historyGap, signedInR(p) {
                store(p, 1 << UInt64(server.log.count - 1), &cov)
                cov.hit("member.ownChangeStored")
            }
            server.publish(cfg)
        case .deliver(let p, let i):
            store(p, 1 << UInt64(i), &cov)
        case .readStart(let p):
            phones[p].readInFlight = ReadInFlight(lc: phones[p].nextLc, head: server.log.count, seenAtStart: phones[p].seen)
            phones[p].nextLc += 1
        case .queueRead(let p):
            // Round 9: the read stores what was there when it started, and validates only taps it
            // began after; a tap made while it was in flight waits for the next read (§13.7).
            guard let r = phones[p].readInFlight else { return }
            phones[p].readInFlight = nil
            store(p, (1 << UInt64(r.head)) - 1, &cov)
            if (phones[p].arrivals.last?.lc ?? -1) < r.lc { phones[p].readSinceTap = true } else { cov.hit("13.7.readOlderThanTap") }
            phones[p].lastReadLc = max(phones[p].lastReadLc, r.lc)
            phones[p].lastFullReadLc = max(phones[p].lastFullReadLc, r.lc)
            // A read to the head that began after Plain first saw a card qualifies it (row 8).
            for i in phones[p].cards.indices where phones[p].cards[i].pushed && r.seenAtStart.contains(phones[p].cards[i].id) {
                phones[p].cards[i].readSince = true
            }
        case .readTimeout(let p):
            // The read did not reach the head within `replyWait` (offline): the tap is validated
            // against what this phone holds (§13.7). It never qualifies an unmatched card.
            phones[p].readSinceTap = true
            phones[p].readInFlight = nil
            phones[p].lastReadLc = max(phones[p].lastReadLc, phones[p].nextLc)
            cov.hit("13.7.readTimeout")
            if let n = now(p), fold(p, cfg).held, n >= fold(p, cfg).end { cov.hit("13.7.readCrossesZero") }
        case .deliverStart(let p):
            server.startInFlight[p] = false
            deliverStart(p, cfg, &cov)
        case .deliverStray(let p):
            server.strayInFlight[p] = false
            // Another countdown's card (its id is `World.strayId`): the view finds no record for its
            // key and draws the generic card, with no buttons.
            phones[p].cards.append(Card(appearing: server.now, id: World.strayId, pushed: true, a: .r, content: Content(e: 9, z: false, w: 0, end: false),
                                        stamp: 0, drawn: .generic, staleWall: 9, stray: true))
            wake(p)
            cov.hit("13.4#8stray")
        case .deliverContent(let p, let i):
            server.contentInFlight[p] &= ~(1 << UInt32(i))
            deliverContent(p, server.contents[i], &cov)
        case .tap(let p, let v):
            tap(p, v, cfg, &cov)
        case .notifTap(let p, let v):
            tap(p, v, cfg, &cov, fromRow: true)
            cov.hit("13.7.rowAction")
        case .dueWindow(let p):
            phones[p].request?.dueOpen = true
            cov.hit("13.3.dueWindow")
        case .crashAfterFirstRemoval(let p):
            // The first removal of a Can't (§13.7) was made; the process died before its record.
            _ = cantFirstRemoval(p, &cov)
            crash(p, cfg, &cov)
            cov.hit("13.7.firstRemovalThenCrash")
        case .appStep(let p):
            appStep(p, cfg, &cov)
        case .fastStep(let p):
            fastStep(p, cfg, &cov)
        case .fastDeadline(let p):
            stopWithoutLock(p, &cov)
        case .nsePush(let p, let i):
            phones[p].nseDone |= 1 << UInt64(i)
            nseReceive(p, i, cfg, &cov)
        case .nseStep(let p):
            nseAdvance(p, &cov)
        case .nseDeadline(let p):
            submitNSERemoval(p)
            phones[p].nse = nil
            cov.hit("nse.deadline")
        case .nseKill(let p):
            if phones[p].nse == .received, phones[p].request != nil { phones[p].nseDiedEarly = true; cov.hit("R1.4.nseKilledBeforeRemoval") }
            // Killed after its mark, before its first removal: a running Plain removes at once (the
            // mark); with none running the request stays until Plain runs (R1 (4), round 6).
            if phones[p].nse == .marked, phones[p].request != nil, !runs(p) { phones[p].nseOrphaned = true; cov.hit("R1.4.nseKilledAfterMark") }
            phones[p].nse = nil
            cov.hit("nse.killed")
        case .nApply(let p):
            applyNCall(p, cfg, &cov)
        case .aApply(let p):
            applyACall(p, cfg, &cov)
        case .nseApply(let p):
            phones[p].request = nil
            phones[p].nseRemovalAt = nil
            cov.hit("ios.nseRemovalApplied")
        case .dispatch(let p):
            send(p, cfg, &cov)
        case .serverTake(let p, let accepted, let lost):
            serverTake(p, accepted: accepted, replyLost: lost, cfg, &cov)
        case .takeTap(let p):
            let w = phones[p].waiting.removeFirst()
            takeTap(p, w.lc, w.value, moment: w.moment, at: w.at, fired: w.fired, fromRow: w.fromRow, cfg, &cov)
            cov.hit("R5.waitingTapTaken")
        case .fire(let p):
            fire(p, cfg, &cov)
        case .swipe(let p, let id):
            phones[p].cards.removeAll { $0.id == id }
        case .dropRequest(let p):
            phones[p].request = nil
        case .crash(let p):
            crash(p, cfg, &cov)
        case .launch(let p):
            // Round 9: a refused card start is tried again only when Plain comes to the foreground.
            if phones[p].app != .foreground, phones[p].startRefused { phones[p].startRefused = false; cov.hit("13.4.startRetriedAtForeground") }
            open(p)
        case .background(let p):
            // Plain holds a background assertion until its pass ends; then it is suspended.
            phones[p].app = .running
        case .suspend(let p):
            if phones[p].hidden, cardsOfR(p).contains(where: { $0.drawn.words == .full }) { phones[p].hideResidual = true }
            phones[p].app = .suspended
            cov.hit("app.suspended")
        case .chatOpen(let p):
            phones[p].chatOpened = true
            open(p)
            cov.hit("chat.open")
        case .readThenCrash(let p):
            // R1 ordering (3): the read stored a change that ends Wants; the process died before
            // its lock-free removal.
            store(p, (1 << UInt64(server.log.count)) - 1, &cov)
            // A change that ends Wants, or a +5 that makes the pending request ring early.
            if fold(p, cfg).held, !wants(p, cfg) || (phones[p].request.map { earlyFor(p, $0, cfg) } ?? false) {
                phones[p].orphaned = true
            }
            crash(p, cfg, &cov)
            cov.hit("R1.readThenCrash")
        case .callFails(let p, let card):
            if card {
                let c = popA(p)
                callback(p, c.by, failed: true)
            } else {
                let c = phones[p].nCalls.removeFirst()
                callback(p, c.by, failed: true)
            }
            cov.hit("call.failed")
        case .reboot(let p):
            crash(p, cfg, &cov)
            // The calls that reached iOS before the restart are applied; the cards end anyway.
            if phones[p].nseRemovalAt != nil { phones[p].request = nil; phones[p].nseRemovalAt = nil }
            while !phones[p].nCalls.isEmpty { applyNCall(p, cfg, &cov) }
            phones[p].aCalls = []
            phones[p].aCallsAt = []
            phones[p].nse = nil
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
            let addWithWords = phones[p].nCalls.contains { if case .add(_, false, _, _, _) = $0 { true } else { false } }
            if let r = phones[p].request, !r.redacted, pending(p) {
                let fired = firedEvidence(p)
                submitRemoval(p)
                if phones[p].rem == .armed { phones[p].rem = fired ? .consumed : .none }
            } else if addWithWords {
                // An add with words still on its way to iOS: the removal follows it and takes it
                // (calls land in order), whatever happens to Plain.
                submitRemoval(p)
                cov.hit("hide.removesAddInFlight")
            }
            if phones[p].deliveredRow == .full { phones[p].deliveredRow = nil }
            if phones[p].record != nil { writeRecord(p, cfg) }
            if !cardsOfR(p).isEmpty { phones[p].fastRedraw = true }
            open(p)
            cov.hit("hide.atOnce")
        case .unhide(let p):
            phones[p].hidden = false; open(p)
        case .signOut(let p):
            firstRemoval(p, cfg, &cov)
            phones[p].signOutOpen = true; open(p)
            // Round 8: every tap still in the journal answers nothing (§13.3 Sign-out), even if
            // the queue drains it after a new sign-in; the outbox keeps actions already made.
            for i in phones[p].journal.indices where !phones[p].journal[i].lost {
                guard case .tap = phones[p].journal[i].kind else { continue }
                phones[p].journal[i].lost = true
                if let j = phones[p].tapLog.firstIndex(where: { $0.lc == phones[p].journal[i].lc }) {
                    phones[p].tapLog[j].lostAtSignOut = true
                }
                cov.hit("signOut.journalTapLost")
            }
        case .signIn(let p, let a):
            phones[p].account = a; open(p)
        case .block(let p):
            firstRemoval(p, cfg, &cov)
            phones[p].blocked = true
            open(p)
            phones[p].journal.append(Entry(lc: phones[p].nextLc, kind: .cut))
            phones[p].cutLcs.append(phones[p].nextLc)
            phones[p].cutLc = phones[p].nextLc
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
        case .senderLeave, .senderRejoin:
            // S's own action on its phone: the phone knows it at once (its own log entry).
            server.log.append(SEvent(kind: e == .senderLeave ? .senderLeave : .senderRejoin, at: server.now))
            sender.stored |= 1 << UInt64(server.log.count - 1)
            sender.app = .foreground
            server.publish(cfg)
            cov.hit(e == .senderLeave ? "sender.leave" : "sender.rejoin")
        case .sBlock:
            sender.blockedR = true
            sender.app = .foreground
            cov.hit("sender.blocksR")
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
            } else if phones[p].rem == .consumed, !callbackPending(p, add: true) {
                // A request pending under consumed came from an add iOS applied after its
                // reminder was consumed (rang, or its fire moment passed while the add was out):
                // G8, never twice. Removed at once; consumed stays.
                submitRemoval(p)
                cov.hit("13.3.consumedPendingRemoved")
            } else if phones[p].rem == .armed, let r = phones[p].request, earlyFor(p, r, cfg) {
                // Round 9 (lead 2026-12-11): also inside the 2 s due window; the read-back records
                // consumed only if it rang (delivered), else the pass adds it for the new end.
                // Round 6: a stored +5 makes the pending request ring before the end. It is removed
                // at once, without the lock (a stalled call may hold it), like every removal Plain
                // owes; the pass adds it for the new end (step 3).
                submitRemoval(p)
                phones[p].rem = .none
                cov.hit(phones[p].lock == nil ? "13.3.obsoleteRemoved" : "13.3.obsoleteRemovedNoLock")
            }
        }
        // Ghosts: a running Plain has now seen every request the system applied (an owed removal
        // is made in this same step, without the lock), except one whose own callback is about to
        // check it. A card is acted on by the pass (an end is a call), so it counts as seen once a
        // running Plain's pass has nothing left to do.
        for p in phones.indices where runs(p) {
            if phones[p].request?.checked == false, !callbackPending(p, add: true) { phones[p].request?.checked = true }
            if phones[p].op == nil, phones[p].fastOp == nil, !instantWork(p, cfg) {
                for i in phones[p].cards.indices where !phones[p].cards[i].checked {
                    phones[p].cards[i].checked = true
                    phones[p].cards[i].checkedAt = server.now
                }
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
        for p in phones.indices where phones[p].nseOrphaned {
            if phones[p].request == nil || runs(p) { phones[p].nseOrphaned = false }
        }
        // Ghosts (round 9): consumed once is for good (G8); a row that went clears its action rule.
        for p in phones.indices {
            if phones[p].rem == .consumed { phones[p].consumedEver = true }
            if phones[p].deliveredRow == nil { phones[p].rowAnsweredNothing = false }
        }
        // Ghost (round 7): since when Plain's process has run without a break.
        for p in phones.indices {
            if runs(p), !phones[p].wasRunning { phones[p].runningSince = server.now }
            phones[p].wasRunning = runs(p)
        }
        // The round-7 time ghosts are only compared as "more than one tick ago", so each is clamped
        // to server now - 2 and zeroed when unused: equal states stay equal for the search's dedup.
        let floor = server.now - 2
        for p in phones.indices {
            phones[p].runningSince = runs(p) ? max(phones[p].runningSince, floor) : 0
            phones[p].stopAt = phones[p].stopLc == nil ? 0 : max(phones[p].stopAt, floor)
            phones[p].aCallsAt = phones[p].aCallsAt.map { max($0, floor) }
            for i in phones[p].cards.indices {
                if phones[p].cards[i].checked {
                    phones[p].cards[i].checkedAt = max(phones[p].cards[i].checkedAt, floor)
                    phones[p].cards[i].appearedAt = 0
                } else {
                    phones[p].cards[i].appearedAt = max(phones[p].cards[i].appearedAt, floor)
                    phones[p].cards[i].checkedAt = 0
                }
            }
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

    /// The request was added for an end before the one this phone has stored (a +5 it read), and
    /// the countdown still runs on the stored end: it would ring early (round 6).
    func earlyFor(_ p: Int, _ r: Request, _ cfg: Config) -> Bool {
        let f = fold(p, cfg)
        return f.held && r.end < f.end && (now(p).map { $0 < f.end } ?? true)
    }

    mutating func senderSends(_ k: SEvent.Kind, _ cfg: Config) {
        server.log.append(SEvent(kind: k, at: server.now))
        if cfg.modified == .encryptedOnlyChanges { server.encryptedOnly |= 1 << UInt64(server.log.count - 1) }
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
        if phones[p].rem == .armed {
            phones[p].rem = fired ? .consumed : .none
            // §13.3 row 3 (armed, Wants fails: Plain's removal), made at once without the lock.
            if !fired { cov.hit("13.3#3") }
        }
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
    /// now, applied by `nApply` in the order made; a fire in between is R1 ordering (1).
    mutating func submitRemoval(_ p: Int) {
        let ph = phones[p]
        // A removal of the identifier also removes what an add made before it brings (in order).
        guard ph.request != nil || ph.nCalls.contains(where: \.isAdd) else { return }
        if case .remove? = ph.nCalls.last { return }
        phones[p].nCalls.append(.remove(at: server.now))
    }

    /// A card call is the system's once made: queued with the time it was made.
    mutating func pushA(_ p: Int, _ c: ACall) {
        phones[p].aCalls.append(c)
        phones[p].aCallsAt.append(server.now)
    }

    mutating func popA(_ p: Int) -> ACall {
        phones[p].aCallsAt.removeFirst()
        return phones[p].aCalls.removeFirst()
    }

    /// Stores events on phone p (a delivery, a queue read, its own change). Round 7: each leave of
    /// the account it learns is a chat cut journaled at once, in the order learned (G11), so a tap
    /// made after it is newer than the cut and lifts it; never a cut ordered later by the queue.
    mutating func store(_ p: Int, _ mask: UInt64, _ cov: inout Coverage) {
        let new = mask & ~phones[p].stored
        phones[p].stored |= mask
        guard phones[p].account == .r else { return }
        for i in server.log.indices where new & (1 << UInt64(i)) != 0 && server.log[i].kind == .leave {
            phones[p].leavesCut += 1
            phones[p].journal.append(Entry(lc: phones[p].nextLc, kind: .cut))
            phones[p].cutLcs.append(phones[p].nextLc)
            phones[p].cutLc = phones[p].nextLc
            phones[p].nextLc += 1
            cov.hit("G11.leaveCutAtStore")
        }
    }

    /// The NSE's removal: its own process, so its own queue (applied independently of Plain's).
    mutating func submitNSERemoval(_ p: Int) {
        let ph = phones[p]
        guard ph.request != nil || ph.nCalls.contains(where: \.isAdd) else { return }
        if ph.nseRemovalAt == nil { phones[p].nseRemovalAt = server.now }
    }

    mutating func crash(_ p: Int, _ cfg: Config, _ cov: inout Coverage) {
        phones[p].readInFlight = nil
        // R1 (3), round 7: the process knew a removal was owed (its next reminder work is one: a
        // clock that moved the ring past the grace, a +5, a mark) and died before making it.
        if runs(p), pending(p), case .begin(.remRemove, _)? = reminderWork(p, cfg) {
            phones[p].orphaned = true
            cov.hit("R1.3.diedOwingRemoval")
        }
        // The Hide's card redraws die with it: residual R4 (§13.9).
        if phones[p].hidden, cardsOfR(p).contains(where: { $0.drawn.words == .full }) { phones[p].hideResidual = true }
        phones[p].app = .dead
        if !phones[p].waiting.isEmpty { cov.hit("R5.waitingTapLost") }
        phones[p].lostTaps += phones[p].waiting.map(\.lc)
        phones[p].waiting = []
        // The connection dies with the process: an action in flight is sent again (the server
        // answers a retry of one it took with the copy it has).
        for i in phones[p].actions.indices where phones[p].actions[i].sent == .inFlight { phones[p].actions[i].sent = .queued }
        phones[p].op = nil
        phones[p].fastOp = nil
        phones[p].fastRedraw = false
        phones[p].redrawPending = []
        if phones[p].lock == .queue || phones[p].lock == .fast { phones[p].lock = nil }
        // The calls it made are the system's now: they still land, with no one waiting for them.
        phones[p].nCalls = phones[p].nCalls.map { $0.orphaned() }
        phones[p].aCalls = phones[p].aCalls.map { $0.orphaned() }
    }

    /// The system's callback reaches the continuation that made the call, if it still lives.
    mutating func callback(_ p: Int, _ by: Holder?, failed: Bool) {
        guard let by else { return }
        if by == .queue, var o = phones[p].op, o.phase == 1 {
            o.phase = 2; o.failed = o.failed || failed; phones[p].op = o
        } else if by == .fast, var o = phones[p].fastOp, o.phase == 1 {
            o.phase = 2; o.failed = o.failed || failed; phones[p].fastOp = o
        }
    }

    /// iOS applies the oldest notification call (adds and removals, in the order made).
    mutating func applyNCall(_ p: Int, _ cfg: Config, _ cov: inout Coverage) {
        let c = phones[p].nCalls.removeFirst()
        switch c {
        case .remove:
            phones[p].request = nil
            cov.hit("ios.removalApplied")
        case .add(let interval, let redacted, let by, _, let end):
            let ok = phones[p].notifAuth
            if ok {
                // A time-interval trigger counts from when iOS takes the add: one applied late
                // fires late (the pass replaces it, §13.3 step 4).
                phones[p].request = Request(fire: server.now + interval, redacted: redacted, end: end, checked: false)
                if by == nil { cov.hit("R1.2.addAfterDeath") }
            }
            callback(p, by, failed: !ok)
        }
    }

    /// ActivityKit applies the oldest card call (starts, updates and ends, in the order made).
    mutating func applyACall(_ p: Int, _ cfg: Config, _ cov: inout Coverage) {
        let c = popA(p)
        var failed = false
        switch c {
        case .start(let id, let w, let e, let stale, let wall, let by):
            if !phones[p].laAuth {
                failed = true
            } else {
                let card = Card(appearing: server.now, id: id, pushed: false, a: .r,
                                content: Content(e: e, z: false, w: w - 1, end: false),
                                stamp: server.now + phones[p].wallOffset, drawn: renderCard(p, staleWall: stale),
                                drawnWall: server.now + phones[p].wallOffset,
                                staleWall: stale, wallAtWrite: wall, checked: false)
                phones[p].cards.append(card)
                if by == nil { cov.hit("R5.startAfterDeath") }
                if phones[p].stopLc != nil { phones[p].cardAfterCant = phones[p].cardAfterCant ?? "a local card started after the Can't" }
            }
        case .end(let id, _):
            phones[p].cards.removeAll { $0.id == id }
        case .redraw(let id, let content, let stamp, let stale, let wall, _):
            if let i = phones[p].cards.firstIndex(where: { $0.id == id }) {
                if stamp >= phones[p].cards[i].stamp {
                    var card = phones[p].cards[i]
                    if !card.pushed, card.content.e != content.e || card.content.z != content.z { cov.hit("13.4#5") }
                    card.content.e = content.e
                    card.content.z = content.z
                    card.staleWall = stale
                    card.wallAtWrite = wall
                    // The view reads the App Group record as it is when the update lands.
                    card.drawn = renderCard(p, staleWall: stale)
                    card.drawnWall = server.now + phones[p].wallOffset
                    phones[p].cards[i] = card
                    cov.hit("13.4#4")
                } else {
                    cov.hit("redraw.overtaken")
                }
            }
        }
        callback(p, c.by, failed: failed)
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
        phones[p].cards.append(Card(appearing: server.now, id: id, pushed: true, a: .r, content: content, stamp: content.w,
                                    drawn: renderCard(p, staleWall: content.e), drawnWall: server.now + phones[p].wallOffset,
                                    staleWall: content.e, wallAtWrite: 0, missedContent: missed, checked: false))
        // R5, owner-accepted 2026-12-11 ("keep, accept the flash"): a push-to-start may land after
        // a Can't (APNs reorders); the first finished pass of Plain, which this push wakes, ends
        // it. Bounded, not forbidden: `noCardAfterCant` checks the bound (`checked`).
        // A push-to-start wakes Plain in the background for a moment (§9.1 prototype).
        wake(p)
        cov.hit("13.4#1")
        if !fold(p, cfg).held { cov.hit("13.4#8") }
    }

    mutating func deliverContent(_ p: Int, _ c: Content, _ cov: inout Coverage) {
        let drawn = renderCard(p, staleWall: c.e)
        for i in phones[p].cards.indices.reversed() where phones[p].cards[i].pushed && !phones[p].cards[i].stray {
            guard c.w >= phones[p].cards[i].stamp else { cov.hit("stamp.olderIgnored"); continue }
            if c.end {
                phones[p].cards.remove(at: i)
                cov.hit("13.4#10")
            } else {
                phones[p].cards[i].content = c
                phones[p].cards[i].stamp = c.w
                phones[p].cards[i].drawn = drawn
                phones[p].cards[i].drawnWall = server.now + phones[p].wallOffset
                phones[p].cards[i].staleWall = c.e
                phones[p].cards[i].wallAtWrite = 0
                cov.hit("13.4#6")
            }
        }
    }

    // MARK: Taps (§13.7)

    mutating func tap(_ p: Int, _ v: Ans, _ cfg: Config, _ cov: inout Coverage, fromRow: Bool = false) {
        let lc = phones[p].nextLc
        phones[p].nextLc += 1
        phones[p].arrivals.append(WaitingTap(lc: lc, value: v, moment: nil, at: server.now))
        wake(p)
        // R5 design (b): a Can't that arrives while a local card start is in flight waits for it
        // (it removes the reminder at once), and every tap after it waits behind it, in order.
        if cfg.cantWaitsForStarts, signedInR(p), !phones[p].waiting.isEmpty || (v == .cant && startInFlight(p)) {
            let fired = v == .cant ? cantFirstRemoval(p, &cov) : false
            phones[p].waiting.append(WaitingTap(lc: lc, value: v, moment: now(p), at: server.now, fired: fired, fromRow: fromRow))
            cov.hit("R5.tapWaitsForStart")
            return
        }
        takeTap(p, lc, v, moment: now(p), at: server.now, fromRow: fromRow, cfg, &cov)
    }

    /// A Can't's first removal (§13.7): before anything else, without the lock or the journal.
    /// Round 6: it records nothing (the durable reminder record changes only with the Can't's
    /// journal append, in `takeTap`), so a process killed right after it leaves `armed`, which the
    /// next pass finds missing and records consumed (R1b, G8). Returns the evidence that it fired.
    @discardableResult
    mutating func cantFirstRemoval(_ p: Int, _ cov: inout Coverage) -> Bool {
        guard pending(p) || phones[p].deliveredRow != nil || phones[p].nCalls.contains(where: \.isAdd) else { return false }
        let fired = firedEvidence(p)
        submitRemoval(p)
        phones[p].deliveredRow = nil
        cov.hit("13.7.firstRemoval")
        return fired
    }

    /// Plain takes a tap: its intake (§13.7), at the moment it arrived.
    mutating func takeTap(_ p: Int, _ lc: Int, _ v: Ans, moment n: Int?, at: Int, fired: Bool = false, fromRow: Bool = false, _ cfg: Config,
                          _ cov: inout Coverage) {
        phones[p].taken.append(lc)
        guard signedInR(p) else {
            phones[p].actions.append(Action(lc: lc, value: v, moment: nil, sent: .ignored))
            cov.hit("tap.staleAccountIgnored")
            return
        }
        let f = fold(p, cfg)
        let postEnd = v == .none && f.held && f.state == .running && n.map { $0 >= f.end } == true
        phones[p].readSinceTap = false
        phones[p].tapLog.append(TapRecord(lc: lc, value: v, moment: n, at: at, acct: phones[p].account,
                                          blocked: phones[p].blocked, gap: phones[p].historyIncomplete, fromRow: fromRow))
        var firedNow = false
        if v == .cant {
            // The stop's first removal comes before anything else, without the lock (§13.7): a
            // process killed after it has removed the reminder; one killed before it never took
            // the tap. The second removal, under the lock, catches an add that was in flight.
            firedNow = cantFirstRemoval(p, &cov)
            phones[p].stopLc = lc
            phones[p].stopAt = server.now
            phones[p].stopMark = true
            phones[p].stopRemoveOpen = true
            phones[p].stopEndOpen = cardsOfR(p).map(\.id)
            if cfg.cantWaitsForStarts {
                // R5 design (b): the first step ends every card of the countdown too, without the
                // lock: the end is the system's once made, so a process killed after it has ended them.
                for c in cardsOfR(p) where !phones[p].aCalls.contains(.end(id: c.id, by: nil)) {
                    pushA(p, .end(id: c.id, by: nil))
                }
                cov.hit("R5.cantEndsCardsFirst")
            }
            cov.hit("13.7.stop")
        }
        phones[p].journal.append(Entry(lc: lc, kind: .tap(v, moment: n, postEnd: postEnd, unread: !f.held)))
        // The Can't's journal append and its reminder record are one write (round 6): an armed
        // reminder it removed is none (a newer In arms it again), or consumed when it had fired.
        if v == .cant, phones[p].rem == .armed {
            phones[p].rem = fired || firedNow ? .consumed : .none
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
            if let c = cardsOfR(p).first(where: { $0.drawn != renderCard(p, staleWall: $0.staleWall) && !ph.redrawPending.contains($0.id) }) {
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

    /// The NSE receives the push and reads the verification record.
    mutating func nseReceive(_ p: Int, _ i: Int, _ cfg: Config, _ cov: inout Coverage) {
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
        phones[p].nse = .received
        cov.hit("nse.received")
    }

    /// The NSE's next step: the mark, then the first removal (no lock), then the second removal
    /// under the lock (catching an add that was in flight). Round 6: mark first.
    mutating func nseAdvance(_ p: Int, _ cov: inout Coverage) {
        switch phones[p].nse {
        case .received:
            phones[p].nseMark = true
            phones[p].nse = .marked
            cov.hit("nse.mark")
        case .marked:
            submitNSERemoval(p)
            phones[p].nse = .removed
            cov.hit("nse.firstRemoval")
        case .removed:
            submitNSERemoval(p)
            phones[p].nse = nil
            cov.hit("nse.lock")
        case nil:
            break
        }
    }

    // MARK: Outbox

    /// The outbox sends its oldest queued action (§13.2). The deadline is checked here, at the
    /// send, on this phone's clock; the request then leaves on the wire, immutable (round 6), and
    /// the server judges it when it takes it (`serverTake`), against its own fold.
    mutating func send(_ p: Int, _ cfg: Config, _ cov: inout Coverage) {
        guard let i = phones[p].actions.firstIndex(where: { $0.sent == .queued }) else { return }
        let a = phones[p].actions[i]
        let f = fold(p, cfg)
        // Ghost: what the outbox read, for the owed-send check.
        if let j = phones[p].tapLog.firstIndex(where: { $0.lc == a.lc }) {
            phones[p].tapLog[j].dispatchNow = now(p)
            phones[p].tapLog[j].dispatchStored = phones[p].stored
        }
        if f.held, !a.postEnd, let n = now(p), n >= f.end {
            phones[p].actions[i].sent = .dropped
            cov.hit("outbox.droppedLate")
            return
        }
        phones[p].actions[i].sent = .inFlight
        server.wire.append(WireReq(phone: p, lc: a.lc, value: a.value))
        cov.hit("outbox.sent")
    }

    /// The server takes phone p's oldest request on the wire, whether or not the process that sent
    /// it still runs. It keys an action by its phone and `lc`: a retry of one it already took is
    /// answered with the copy it has, never stored twice (§5.2's outbox, idempotent). The reply
    /// reaches the outbox only while the action is still in flight there (the process that sent it
    /// did not die); a lost reply makes the outbox send it again.
    mutating func serverTake(_ p: Int, accepted: Bool, replyLost: Bool, _ cfg: Config, _ cov: inout Coverage) {
        guard let i = server.wire.firstIndex(where: { $0.phone == p }) else { return }
        let req = server.wire.remove(at: i)
        let result: Action.Sent
        if let k = serverIndex(p, req.lc) {
            result = .sent(k)
            cov.hit("outbox.retryDeduplicated")
        } else if accepted {
            server.log.append(SEvent(kind: .answer(req.value, phone: p, lc: req.lc), at: server.now))
            phones[p].sentLcs.append(req.lc)
            server.publish(cfg)
            result = .sent(server.log.count - 1)
            cov.hit("server.answerTaken")
        } else {
            result = .refused
        }
        guard let j = phones[p].actions.firstIndex(where: { $0.lc == req.lc && $0.sent == .inFlight }) else {
            cov.hit("server.replyToNoOne")
            return
        }
        if replyLost {
            phones[p].actions[j].sent = .queued
            cov.hit("outbox.replyLost")
            return
        }
        phones[p].actions[j].sent = result
        if result == .refused {
            phones[p].refused.append(req.lc)
            cov.hit("outbox.refused")
        }
    }

    // MARK: iOS fires

    mutating func fire(_ p: Int, _ cfg: Config, _ cov: inout Coverage) {
        guard let r = phones[p].request else { return }
        let ph = phones[p]
        phones[p].request = nil
        phones[p].chatOpened = false
        phones[p].op?.sawFire = true
        phones[p].fastOp?.sawFire = true
        guard ph.notifAuth else { cov.hit("fire.silentNotificationsOff"); return }
        let serverFold = foldEvents(server.log, stored: (1 << UInt64(server.log.count)) - 1, cfg)
        let known = ph.stopMark || ph.nseMark || (fold(p, cfg).held && !wants(p, cfg))
        var bad: String?
        if r.redacted == false && ph.hidden {
            bad = "rang with the words of a hidden message"
        } else if known {
            bad = "rang after a stop, an NSE mark, or a change this phone had processed"
        } else if earlyFor(p, r, cfg) {
            // Round 6: checked against the end this phone stored, not only at quiescence.
            bad = "rang before the end this phone had stored (a +5 it had read)"
        } else if ph.rings >= 1 {
            bad = "rang twice"
        } else if let n = now(p), n >= fold(p, cfg).end + cfg.grace {
            // Never past the late grace, on this phone's own clock (§13.3 step 4, G3).
            bad = "rang past the late grace"
        } else if ph.rem == .consumed {
            bad = "rang after the reminder was consumed (G8)"
        }
        // A wrong ring is exempt only with a witness of a stated ordering (§13.9): (1) a removal
        // submitted less than a tick before and not yet applied; (2) the request came from an add
        // iOS applied after Plain died or was suspended, with no Plain run since; (3) the process
        // that read the change died before its removal, with no Plain run since.
        if let b = bad {
            if ph.removalInFlight {
                phones[p].lateRemovalRings += 1
                cov.hit("R1.1")
            } else if !r.checked {
                phones[p].orphanRings += 1
                cov.hit("R1.2")
            } else if ph.orphaned {
                phones[p].orphanRings += 1
                cov.hit("R1.3")
            } else if ph.nseOrphaned {
                phones[p].orphanRings += 1
                cov.hit("R1.4")
            } else {
                phones[p].badRing = b
            }
        } else if serverFold.state != .running || serverFold.end != (ph.verificationEnd ?? serverFold.end) || !serverFold.member || serverFold.deleted {
            phones[p].unknownChangeRings += 1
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
            // Ghost: an unmatched pushed card is ended only by row 8 after a qualifying read, by
            // row 8a, by a stop or by sign-out (§13.4 step 3).
            // Round 9: "qualifying" from the ghosts, not the reducer's flag: a read whose start lc
            // is at least the lc current when Plain first saw the card finished.
            if case .cardEnd(let id, _) = k, let c = phones[p].cards.first(where: { $0.id == id }),
               c.pushed, c.stray || !fold(p, cfg).held,
               phones[p].lastFullReadLc < (c.seenLc ?? Int.max),
               !["13.4#8a", "signOut.end", "13.7.queueClosesStop"].contains(rule) {
                phones[p].unmatchedEndedEarly = true
            }
            begin(p, k, holder: .queue, cfg, &cov)
        case .drain:
            drain(p, cfg, &cov)
        case .promote:
            // An unread action is validated when its countdown is read (§13.2): one that answers
            // nothing (void, cancelled, not answerable) is ignored, and a stop it made is cleared.
            let valid = answerable(p, cfg)
            let judge = judgeNow(p)
            for i in phones[p].actions.indices where phones[p].actions[i].unread {
                let lc = phones[p].actions[i].lc
                if let j = phones[p].tapLog.firstIndex(where: { $0.lc == lc }) { phones[p].tapLog[j].promoted = judge }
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
            phones[p].cutLcs.append(phones[p].nextLc)
            phones[p].cutLc = phones[p].nextLc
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

    /// The durable facts `Answerable` reads, as a ghost for the answer oracle.
    func judgeNow(_ p: Int) -> Judge {
        Judge(stored: phones[p].stored, signedIn: signedInR(p), blocked: phones[p].blocked, gap: phones[p].historyIncomplete)
    }

    mutating func drain(_ p: Int, _ cfg: Config, _ cov: inout Coverage) {
        let e = phones[p].journal.removeFirst()
        switch e.kind {
        case .cut:
            // Round 8: a cut acts from when it is learned (its `lc` set then); draining it only
            // keeps its place in the one local order.
            phones[p].cutLc = max(phones[p].cutLc ?? e.lc, e.lc)
            cov.hit("G11.cut")
        case .tap(let v, let moment, _, let unread):
            // Round 9 ghost: validated only after a read (or its timeout) that began after it.
            if signedInR(p), server.accepted, phones[p].lastReadLc <= e.lc {
                phones[p].drainedBeforeRead = true
            }
            let f = fold(p, cfg)
            if let j = phones[p].tapLog.firstIndex(where: { $0.lc == e.lc }) {
                phones[p].tapLog[j].drained = judgeNow(p)
                phones[p].tapLog[j].unreadAtDrain = signedInR(p) && unread && !f.held
            }
            // "A plain reaction after the end" is decided here, after the read to the head, from
            // the tap's own moment: the fold at the tap may have missed a +5.
            let postEnd = v == .none && f.held && f.state == .running && (moment.map { $0 >= f.end } ?? false)
            var a = Action(lc: e.lc, value: v, moment: moment)
            if !signedInR(p) || e.lost {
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
                if a.sent == .ignored, phones[p].tapLog.first(where: { $0.lc == e.lc })?.fromRow == true {
                    phones[p].rowAnsweredNothing = true
                    cov.hit("13.7.rowActionAnsweredNothing")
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
            phones[p].nextCardId = id + 1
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
            // Make the call: it is the system's from now on (World.swift, "System calls"). Calls
            // with a callback wait for it (phase 1); a removal has none (phase 2 at once).
            switch o.kind {
            case .remAdd(_, let redacted):
                // The interval is computed from Plain's clock right before the call, never at the
                // intent: a stalled pass never adds a request that rings late (§13.3 step 4). At or
                // past the end only the late grace adds, for the next moment, within the grace.
                var interval: Int?
                if let n = now(p) {
                    if n < f.end { interval = f.end - n }
                    else if n + 1 < f.end + cfg.grace { interval = 1 }
                }
                if let interval {
                    // The words are read right before the call too: a Hide during a stalled pass
                    // is never undone by an add that captured the words earlier.
                    if phones[p].consumedEver { phones[p].addAfterConsumed = true }
                    phones[p].nCalls.append(.add(interval: interval, redacted: redacted || phones[p].hidden, by: holder,
                                                 at: server.now, end: f.end))
                    phones[p].remFire = server.now + interval
                    o.phase = 1
                } else {
                    o.failed = true
                    o.phase = 2
                    cov.hit("13.3.addTooLate")
                }
            case .remRemove(_, _, _, let delivered, _):
                o.sawFire = o.sawFire || firedEvidence(p)
                submitRemoval(p)
                if delivered { phones[p].deliveredRow = nil }
                o.phase = 2
            case .rowRemove:
                phones[p].deliveredRow = nil
                o.phase = 2
            case .cardEnd(let id, _):
                pushA(p, .end(id: id, by: holder))
                o.phase = 1
            case .cardStart(let id, let w):
                let stale = staleWallFor(p, f.end) ?? f.end
                pushA(p, .start(id: id, w: w, e: f.end, staleWall: stale, wall: phones[p].wallOffset, by: holder))
                o.phase = 1
            case .redraw(let id, let content, let stamp, let stale, let wall):
                pushA(p, .redraw(id: id, content: content, stamp: stamp, staleWall: stale, wall: wall, by: holder))
                o.phase = 1
            }
        } else if o.phase == 1 {
            // Waiting for the system's callback.
            return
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
                // A +5 stored while the call was out (round 6): the request rings early; removed,
                // and the pass adds it for the new end.
                if pending(p), let r = phones[p].request, earlyFor(p, r, cfg) {
                    submitRemoval(p)
                    phones[p].rem = o.sawFire ? .consumed : .none
                    cov.hit("13.3.endMovedAfterAdd")
                }
                // Whatever ended Wants while the call was out (a sign-out, a block, a leave) is
                // checked after it too, like the marks.
                if pending(p), phones[p].signOutOpen || !wants(p, cfg) {
                    submitRemoval(p)
                    phones[p].rem = o.sawFire ? .consumed : .none
                    cov.hit("13.3.wantsEndedAfterAdd")
                }
                // The second check ran: this request has been seen by a running Plain.
                phones[p].request?.checked = true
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
                if o.failed { cov.hit("13.4.startFailed"); phones[p].startRefused = true }
                if let i = phones[p].cards.firstIndex(where: { $0.id == id }) {
                    if !phones[p].cards[i].checked { phones[p].cards[i].checkedAt = server.now }
                    phones[p].cards[i].checked = true
                    // The verification write at `w` and its read-back (§13.4 Stamps).
                    if w >= phones[p].cards[i].stamp {
                        phones[p].cards[i].content.w = w
                        phones[p].cards[i].stamp = w
                        phones[p].cards[i].drawn = renderCard(p, staleWall: phones[p].cards[i].staleWall)
                        phones[p].cards[i].drawnWall = server.now + phones[p].wallOffset
                    }
                    if phones[p].cards[i].content.w == w {
                        phones[p].verified.append(id)
                        cov.hit("13.4#2")
                    } else {
                        cov.hit("13.4.unverified")
                    }
                    phones[p].seen.append(id)
                    if phones[p].cards[i].seenLc == nil { phones[p].cards[i].seenLc = phones[p].nextLc }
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

    /// S's Wants: its own countdown, accepted, running; no answer needed (§13.6). A leave (or a
    /// removal) of S is a chat cut on S's devices that nothing lifts (R40, P16): a rejoin does not
    /// bring the effects back.
    func senderWants(_ cfg: Config) -> Bool {
        let f = senderFold(cfg)
        return f.held && f.state == .running && !f.void && !f.senderLeft
    }

    /// Who S's card and reminder name as in: R, unless S blocked R (P7: dropped from then on).
    func senderNames(_ cfg: Config) -> Ans {
        if sender.blockedR { return .none }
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
        let f = row(cfg)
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
