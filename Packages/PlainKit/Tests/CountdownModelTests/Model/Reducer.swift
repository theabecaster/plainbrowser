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
    /// A removal made at once, without the effect lock (§13.9; Effects.swift).
    case now(AtOnce)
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

    /// A stop's open intents still have a call to make (the diff's `.stop` scope).
    func stopWork(_ p: Int, _ cfg: Config) -> Bool { effectWork(p, cfg, .stop) != nil }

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
        if ph.fastOp == nil, ph.lock == nil, stopWork(p, cfg) || ph.fastRedraw { return true }
        return false
    }

    // MARK: Reconcile (G13: resolve open intents against the system's lists, final fact first)

    /// The read-back: the third and last writer of the reminder's record `rem` (Effects.swift).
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
        var rem = ph.rem
        switch rem {
        case .arming:
            rem = isPending ? .armed : firedEvidence(p) ? .consumed : .none
        case .removing(let decided):
            // The final fact first (G13): a request still pending means the removal never ran;
            // the pass decides again.
            rem = isPending ? .armed : decided || firedEvidence(p) || ph.nseMark ? .consumed : .none
        case .armed:
            if ph.request == nil { rem = .consumed }
        case .none:
            if isPending, let r = ph.request { rem = .armed; ph.remFire = r.fire; ph.remRedacted = r.redacted }
            // A delivered row read back: it fired after Plain recorded its own removal (R1
            // ordering (1)); consumed for good, never added again (G8).
            else if ph.deliveredRow != nil { rem = .consumed }
        case .consumed:
            break
        }
        // An NSE mark consumes the reminder (§13.3, the extension's removals).
        if ph.nseMark && ph.request == nil { rem = .consumed }
        if rem != ph.rem {
            let cause = consumeCause(p, cfg, resolving: ph.rem)
            ph.rem = rem
            ph.traceRem(rem, cause: cause)
        }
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
            if let i = ph.cards.firstIndex(where: { $0.id == id }) {
                if ph.cards[i].seenLc == nil { ph.cards[i].seenLc = ph.nextLc }
                // Ghost: the trace records the moment Plain first saw it.
                if ph.cards[i].traceSeenLc == nil { ph.cards[i].traceSeenLc = ph.nextLc }
            }
        }
        if ph.startIntent != nil { ph.startIntent = nil }
        return ph
    }

    // MARK: The queue's next work

    /// The queue's next step: the read-back first, then what comes before the journal (removals owed
    /// at once, a sign-out's and a stop's open intents), the journal in lc order, then the pass's
    /// effects. Every effect comes from the one diff (`effectWork`, Effects.swift).
    func queueWork(_ p: Int, _ cfg: Config) -> Work? {
        let ph = phones[p]
        guard runs(p), ph.op == nil, ph.lock == nil else { return nil }
        // Intake first (round 6): taps that wait for a card start are taken before the queue's
        // next work, so nothing the queue records (a reconcile of the reminder) overtakes them.
        guard ph.waiting.isEmpty else { return nil }
        if reconciled(p, cfg) != ph { return .reconcile }
        // A sign-out's and a stop's open intents are closed before anything a later entry causes (§13.7).
        if let w = effectWork(p, cfg, .first) { return w }
        if ph.signOutOpen { return .signOutFinish }
        let f = fold(p, cfg)
        // A leave the account made (on any phone) is a chat cut on this phone (G11).
        if ph.account == .r, f.leaves > ph.leavesCut { return .leaveCut }
        // A tap is drained (validated) only after a queue read that began after it (round 10: its
        // start lc above the tap's) has finished or timed out.
        if let head = ph.journal.first {
            if case .tap = head.kind, ph.readLc <= head.lc, ph.account == .r {
                // waits for the read; the rest of the queue goes on
            } else {
                return .drain
            }
        }
        if f.held, ph.actions.contains(where: \.unread) { return .promote }
        return effectWork(p, cfg)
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

    /// A tap at the journal's head waits for a queue read that began after it (its start lc above
    /// the tap's) to finish or time out.
    func waitsForRead(_ p: Int) -> Bool {
        let ph = phones[p]
        guard runs(p), ph.account == .r, let head = ph.journal.first, ph.readLc <= head.lc else { return false }
        if case .tap = head.kind { return true }
        return false
    }

    /// A queue read is owed (§13.7, §13.4 row 8, round 11): an event this phone lacks, a tap no
    /// read has validated, or an unmatched card no read has qualified.
    func readOwed(_ p: Int, _ cfg: Config) -> Bool {
        let all = visibleLog()
        return phones[p].stored & all != all || tapOwesRead(p) || cardOwesRead(p, cfg)
    }

    /// Round 12: the events a read can return. Before the send is accepted (or after it failed)
    /// the server holds no countdown for the recipients: a read returns nothing, and it still
    /// finishes, so every obligation that waits for a read (a tap's validation, an unmatched
    /// card's end) is met whether or not S's send went through.
    func visibleLog() -> UInt64 { server.accepted ? (1 << UInt64(server.log.count)) - 1 : 0 }

    /// Round 11: an unmatched pushed card (another countdown's, or one this phone does not hold)
    /// that no read to the head begun after Plain first saw it has qualified (§13.4 row 8): a read
    /// is owed for it, whether or not the phone already holds every event.
    func cardOwesRead(_ p: Int, _ cfg: Config) -> Bool {
        let ph = phones[p]
        let f = fold(p, cfg)
        // A card for a chat the signed-in account has left ends at once by 13.4#8left, with no read.
        if ph.account == .r && !f.member { return false }
        return ph.cards.contains { c in
            c.pushed && c.a == ph.account && (c.stray || !f.held) && (c.seenLc.map { $0 > ph.fullReadLc } ?? false)
        }
    }

    /// A journal tap no finished read has validated yet: a new read is owed.
    func tapOwesRead(_ p: Int) -> Bool {
        let ph = phones[p]
        return ph.journal.contains { e in
            if case .tap = e.kind { e.lc >= ph.readLc } else { false }
        }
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
            // Round 12: a read needs only a running Plain signed in (reads are per account); it
            // never waits for S's send to be accepted (`visibleLog`).
            if running, ph.account == .r {
                if ph.readInFlight != nil {
                    add(.queueRead(p))
                } else if readOwed(p, cfg) {
                    add(.readStart(p))
                    if cfg.individualDelivery && full {
                        for i in server.log.indices where visibleLog() & (1 << UInt64(i)) != 0 && ph.stored & (1 << UInt64(i)) == 0 { add(.deliver(p, i)) }
                    }
                }
            }
            // Round 11: a timeout ends a read in flight (its own attempt), never one not started.
            if ph.readInFlight != nil, waitsForRead(p) { add(.readTimeout(p)) }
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
                } else if ph.lock == nil, ph.fastRedraw || stopWork(p, cfg) {
                    add(.fastStep(p))
                }
                if ph.fastOp == nil, ph.lock != nil, ph.lock != .fast, stopWork(p, cfg) { add(.fastDeadline(p)) }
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
            if running, ph.account == .r, pending(p), ph.stored != visibleLog() { add(.readThenCrash(p)) }
            add(.reboot(p))
            if !ph.unlocked { add(.unlock(p)) }
            if ph.sampled { add(.wallJump(p, 2)) }
            // A history gap is something Plain's own sync finds: only a running process learns it.
            if cfg.memberEvents.contains(.historyGap), !ph.historyIncomplete, running { add(.member(.historyGap, p)) }
            add(.notifications(p, !ph.notifAuth))
            add(.liveActivities(p, !ph.laAuth))
            if ph.unlocked {
                if ph.account == .r && !ph.signOutOpen { add(.signOut(p)) }
                if ph.account == .none && !ph.signOutOpen { add(.signIn(p, .r)); add(.signIn(p, .other)) }
                // Round 11: Hide, block and mute are the account's (they follow it to every phone),
                // made while signed in as R.
                if signedInR(p), server.accepted {
                    add(ph.hidden ? .unhide(p) : .hide(p))
                    add(ph.blocked ? .unblock(p) : .block(p))
                    if !ph.muted { add(.mute(p)) }
                }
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
            switch m {
            case .leave: server.log.append(SEvent(kind: .leave, at: server.now)); open(p)
            case .rejoin: server.log.append(SEvent(kind: .rejoin, at: server.now)); open(p)
            case .deleteConversation: server.log.append(SEvent(kind: .deleteThrough, at: server.now)); open(p)
            case .historyGap: phones[p].historyIncomplete = true
            }
            // Round 6: this phone's own leave, rejoin or Delete Conversation is stored here at once
            // (its own log entry, like S's own leave), so its pass never re-arms what it removed.
            if m != .historyGap, signedInR(p) {
                store(p, 1 << UInt64(server.log.count - 1), cfg, &cov, own: true)
                cov.hit("member.ownChangeStored")
            }
            // The person's own leave or Delete Conversation ends Wants: its removals go first (§13.9).
            if m == .leave || m == .deleteConversation { removeFirst(p, cfg, &cov) }
            server.publish(cfg)
        case .deliver(let p, let i):
            store(p, 1 << UInt64(i), cfg, &cov)
        case .readStart(let p):
            // Round 11: a read owed only by an unmatched pushed card (row 8), on a phone that
            // holds every event and has no tap waiting.
            if phones[p].stored == visibleLog(), !tapOwesRead(p), cardOwesRead(p, cfg) {
                cov.hit("13.4.unmatchedOwesRead")
            }
            // Round 12: a read before the accept (or after a failed send) returns no event.
            if !server.accepted { cov.hit("read.beforeAccept") }
            phones[p].readInFlight = ReadInFlight(lc: phones[p].nextLc, head: server.accepted ? server.log.count : 0)
            phones[p].trace.readStart = phones[p].nextLc
            phones[p].nextLc += 1
        case .queueRead(let p):
            // Round 9: the read stores what was there when it started, and validates only taps it
            // began after; a tap made while it was in flight waits for the next read (§13.7).
            // Round 10: by lc only: taps below its start lc, cards first seen at or below it.
            guard let r = phones[p].readInFlight else { return }
            phones[p].readInFlight = nil
            store(p, (1 << UInt64(r.head)) - 1, cfg, &cov)
            let laterTap = phones[p].journal.contains { e in
                if case .tap = e.kind { e.lc > r.lc } else { false }
            }
            if laterTap || phones[p].waiting.contains(where: { $0.lc > r.lc }) {
                cov.hit("13.7.readOlderThanTap")
            }
            phones[p].readLc = max(phones[p].readLc, r.lc)
            phones[p].fullReadLc = max(phones[p].fullReadLc, r.lc)
            // Ghost: the trace's own record of the read.
            if let s = phones[p].trace.readStart {
                phones[p].trace.readDone = max(phones[p].trace.readDone, s)
                phones[p].trace.fullReadDone = max(phones[p].trace.fullReadDone, s)
            }
            phones[p].trace.readStart = nil
        case .readTimeout(let p):
            // The read did not reach the head within `replyWait` (offline): the taps it began after
            // are validated against what this phone holds (§13.7). It never qualifies an unmatched
            // card. Round 11: a timeout belongs to its attempt: it ends that read and covers only
            // the taps below its start lc; a tap made while it was in flight waits for a read of
            // its own (which times out on its own too).
            guard let r = phones[p].readInFlight else { return }
            phones[p].readInFlight = nil
            phones[p].readLc = max(phones[p].readLc, r.lc)
            // Ghost: the trace's own copy of the attempt's start.
            if let s = phones[p].trace.readStart { phones[p].trace.readDone = max(phones[p].trace.readDone, s) }
            phones[p].trace.readStart = nil
            let newerTap = phones[p].journal.contains { e in
                if case .tap = e.kind { e.lc > r.lc } else { false }
            }
            if newerTap { cov.hit("13.7.timeoutLeavesNewerTap") }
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
            let held = pending(p)
            _ = cantFirstRemoval(p, cfg, &cov)
            // Ghost (round 12): it took a pending request and its record died with it (R1b).
            if held, !pending(p) { phones[p].trace.unrecordedRemoval = true }
            crash(p, cfg, &cov)
            cov.hit("13.7.firstRemovalThenCrash")
        case .appStep(let p):
            appStep(p, cfg, &cov)
        case .fastStep(let p):
            fastStep(p, cfg, &cov)
        case .fastDeadline(let p):
            stopWithoutLock(p, cfg, &cov)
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
            phones[p].trace.removalsOut -= 1
            cov.hit("ios.nseRemovalApplied")
        case .dispatch(let p):
            send(p, cfg, &cov)
        case .serverTake(let p, let accepted, let lost):
            serverTake(p, accepted: accepted, replyLost: lost, cfg, &cov)
        case .takeTap(let p):
            let w = phones[p].waiting.removeFirst()
            takeTap(p, w.lc, w.value, moment: w.moment, at: w.at, fired: w.fired, rang: w.rang, fromRow: w.fromRow, cfg, &cov)
            cov.hit("R5.waitingTapTaken")
        case .fire(let p):
            fire(p, cfg, &cov)
        case .swipe(let p, let id):
            traceGone(p, id)
            phones[p].cards.removeAll { $0.id == id }
        case .dropRequest(let p):
            // Ghost (round 12): a cause a consumed record may rest on (R34).
            if phones[p].request != nil { phones[p].trace.requestDropped = true }
            phones[p].request = nil
        case .crash(let p):
            crash(p, cfg, &cov)
        case .launch(let p):
            // Round 9: a refused card start is tried again only when Plain comes to the foreground.
            if phones[p].app != .foreground, phones[p].startRefused { phones[p].startRefused = false; cov.hit("13.4.startRetriedAtForeground") }
            // Ghost (round 12), the oracle's own copy, written by the events.
            if phones[p].app != .foreground { phones[p].trace.startRefused = false }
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
            store(p, visibleLog(), cfg, &cov)
            // A change that ends Wants, or a +5 that makes the pending request ring early: the
            // crash event writes the witness (round 12: from the oracle, `crash`).
            crash(p, cfg, &cov)
            cov.hit("R1.readThenCrash")
        case .callFails(let p, let card):
            if card {
                let c = popA(p)
                // Ghost (round 12): the system refused a local card start.
                if case .start = c { phones[p].trace.startRefused = true }
                callback(p, c.by, failed: true)
            } else {
                let c = phones[p].nCalls.removeFirst()
                callback(p, c.by, failed: true)
            }
            cov.hit("call.failed")
        case .reboot(let p):
            crash(p, cfg, &cov)
            // The calls that reached iOS before the restart are applied; the cards end anyway.
            if phones[p].nseRemovalAt != nil { phones[p].request = nil; phones[p].nseRemovalAt = nil; phones[p].trace.removalsOut -= 1 }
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
            // Turning Live Activities off ends this app's live cards: the system's end, so a card
            // Plain had seen is gone for this boot (§13.4 row 11).
            if !on {
                for c in phones[p].cards { traceGone(p, c.id) }
                phones[p].cards = []
                cov.hit("la.off")
            }
        case .hide(let p):
            // Hide acts at once, like a stop (§13.9): the request with words is removed without
            // the lock (the pass adds it again redacted), a delivered row with words goes, the
            // record is rewritten redacted before anything else, and the cards are redrawn.
            // The diff's words rule, reached as far as an add with words still on its way to iOS
            // (the removal follows it and takes it: calls land in order, whatever happens to Plain).
            // Round 11: the Hide is the account's; this phone stores its own at once (`hideActs`).
            accountChange(p, .hide, cfg, &cov)
            open(p)
            cov.hit("hide.atOnce")
        case .unhide(let p):
            accountChange(p, .unhide, cfg, &cov); open(p)
        case .signOut(let p):
            phones[p].signOutOpen = true; open(p)
            // The intent is open: the diff wants nothing of R's; its removals go first (§13.9).
            removeFirst(p, cfg, &cov)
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
            // Round 11: the block is the account's; this phone stores its own at once, which takes
            // its sender cut (G11), and its removals go first (§13.9).
            open(p)
            accountChange(p, .block, cfg, &cov)
            removeFirst(p, cfg, &cov)
        case .unblock(let p):
            accountChange(p, .unblock, cfg, &cov); open(p)
        case .mute(let p):
            accountChange(p, .mute, cfg, &cov); open(p)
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
        // A removal never waits for the effect lock (§13.9): after every event, a running Plain
        // makes the removals the diff owes at once (`effectWork`'s `.atOnce` scope: a mark, `Wants`
        // ended by a read, a gap, a person's action or a stop; a request pending under consumed or
        // after a ring, G8; one a stored +5 makes ring early, inside the due window too, round 9).
        // Adds check the same diff again after their call, so this cannot race an add.
        for p in phones.indices where runs(p) {
            if case .now(let a)? = effectWork(p, cfg, .atOnce) { removeAtOnce(p, a, cfg, &cov) }
        }
        // Ghosts: a running Plain has now seen every request the system applied (an owed removal
        // is made in this same step, without the lock), except one whose own callback is about to
        // check it. A card is acted on by the pass (an end is a call), so it counts as seen once a
        // running Plain's pass has nothing left to do.
        for p in phones.indices where runs(p) {
            // Round 12: from the request's own ghosts (no continuation waits for its result).
            if phones[p].request?.checked == false, phones[p].request?.waiter == false { phones[p].request?.checked = true }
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
        // Ghost: an orphaned removal ends when Plain runs again (a running process does an owed
        // removal before time moves: `blocksTick`); it goes with its request.
        for p in phones.indices where runs(p) && phones[p].request?.diedOwing == true { phones[p].request?.diedOwing = false }
        for p in phones.indices where phones[p].nseOrphaned {
            if phones[p].request == nil || runs(p) { phones[p].nseOrphaned = false }
        }
        // Round 9: a row that went clears its action rule.
        for p in phones.indices where phones[p].deliveredRow == nil { phones[p].rowAnsweredNothing = false }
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
            for i in phones[p].tapLog.indices { phones[p].tapLog[i].takenAt = max(phones[p].tapLog[i].takenAt, floor) }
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
        // Ghost (round 12): a removal issued, not yet applied (R1 (1)).
        phones[p].trace.removalsOut += 1
    }

    /// A card call is the system's once made: queued with the time it was made.
    mutating func pushA(_ p: Int, _ c: ACall) {
        phones[p].aCalls.append(c)
        phones[p].aCallsAt.append(server.now)
        // Round 12 ghosts, written at the call's issue.
        switch c {
        case .end(let id, _):
            for i in phones[p].cards.indices where phones[p].cards[i].id == id { phones[p].cards[i].endCallIssued = true }
            // Plain's own end, kept with its intents until the read-back finds the card gone (G13):
            // a card that leaves after it is never "gone" (row 11), whatever lifts or replaces
            // the stop meanwhile (round 12: a later Can't rewrote the stop's open ends).
            if !phones[p].ending.contains(id) { phones[p].ending.append(id) }
        case .start, .redraw:
            break
        }
    }

    mutating func popA(_ p: Int) -> ACall {
        phones[p].aCallsAt.removeFirst()
        return phones[p].aCalls.removeFirst()
    }

    /// Stores events on phone p (a delivery, a queue read, its own change: `own`). Round 7: each
    /// leave of the account it learns is a chat cut journaled at once, in the order learned (G11),
    /// so a tap made after it is newer than the cut and lifts it; never a cut ordered later by the
    /// queue. Round 11: the same for each block of the sender it learns (a sender cut, G11, made
    /// here or synced from another phone of the account), and the account's settings (block,
    /// Hide, mute) are the latest of each it stored; a Hide it learns acts at once, as on the
    /// phone that made it.
    mutating func store(_ p: Int, _ mask: UInt64, _ cfg: Config, _ cov: inout Coverage, own: Bool = false) {
        let new = mask & ~phones[p].stored
        phones[p].stored |= mask
        guard phones[p].account == .r else { return }
        for i in server.log.indices where new & (1 << UInt64(i)) != 0 {
            switch server.log[i].kind {
            case .leave, .block:
                if server.log[i].kind == .leave { phones[p].leavesCut += 1 }
                phones[p].journal.append(Entry(lc: phones[p].nextLc, kind: .cut))
                phones[p].cutLcs.append(phones[p].nextLc)
                phones[p].cutLc = phones[p].nextLc
                phones[p].nextLc += 1
                if server.log[i].kind == .leave { cov.hit("G11.leaveCutAtStore") } else {
                    cov.hit("G11.blockCutAtStore")
                    if !own { cov.hit("account.blockSynced") }
                }
            case .hide: if !own { cov.hit("account.hideSynced") }
            case .mute: if !own { cov.hit("account.muteSynced") }
            default: break
            }
        }
        var blocked = false, hidden = false, muted = false
        for i in server.log.indices where phones[p].stored & (1 << UInt64(i)) != 0 {
            switch server.log[i].kind {
            case .block: blocked = true
            case .unblock: blocked = false
            case .hide: hidden = true
            case .unhide: hidden = false
            case .mute: muted = true
            default: break
            }
        }
        let hides = hidden && !phones[p].hidden
        phones[p].blocked = blocked
        phones[p].hidden = hidden
        phones[p].muted = muted
        if hides { hideActs(p, cfg, &cov) }
    }

    /// Round 11: an account change made on this phone: in the server's log (the account's, so it
    /// reaches the account's other phones like any stored event), stored here at once.
    mutating func accountChange(_ p: Int, _ k: SEvent.Kind, _ cfg: Config, _ cov: inout Coverage) {
        server.log.append(SEvent(kind: k, at: server.now))
        store(p, 1 << UInt64(server.log.count - 1), cfg, &cov, own: true)
    }

    /// Hide acts at once (§13.9), on the phone that made it and on each phone that learns it: the
    /// request with words is removed without the lock (the pass adds it again redacted), a
    /// delivered row with words goes, the record is rewritten redacted, and the cards are redrawn.
    mutating func hideActs(_ p: Int, _ cfg: Config, _ cov: inout Coverage) {
        removeFirst(p, cfg, &cov, reach: .hide)
        if phones[p].record != nil { writeRecord(p, cfg) }
        if !cardsOfR(p).isEmpty { phones[p].fastRedraw = true }
    }

    /// The NSE's removal: its own process, so its own queue (applied independently of Plain's).
    mutating func submitNSERemoval(_ p: Int) {
        let ph = phones[p]
        guard ph.request != nil || ph.nCalls.contains(where: \.isAdd) else { return }
        if ph.nseRemovalAt == nil {
            phones[p].nseRemovalAt = server.now
            phones[p].trace.removalsOut += 1
        }
    }

    mutating func crash(_ p: Int, _ cfg: Config, _ cov: inout Coverage) {
        phones[p].readInFlight = nil
        phones[p].trace.readStart = nil
        // R1 (3), round 7: the process knew a removal was owed and died before making it.
        // Round 12: the witness is written by this event from the oracle (a ring now would be
        // wrong: a stop, a change, a +5, the grace, the words), with no removal issued for it.
        if runs(p), phones[p].trace.removalsOut == 0, let r = phones[p].request, ringWrong(p, r, cfg, atFire: true) != nil {
            phones[p].request?.diedOwing = true
            cov.hit("R1.3.diedOwingRemoval")
        }
        // The continuation waiting for an add's result dies with the process.
        phones[p].request?.waiter = false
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
            phones[p].trace.removalsOut -= 1
            cov.hit("ios.removalApplied")
        case .add(let interval, let redacted, let by, _, let end, let atStop):
            let ok = phones[p].notifAuth
            if ok {
                // A time-interval trigger counts from when iOS takes the add: one applied late
                // fires late (the pass replaces it, §13.3 step 4). Round 12 ghosts: the add was on
                // its way at the stop (from its call), and a continuation waits for its result.
                phones[p].request = Request(fire: server.now + interval, redacted: redacted, end: end, checked: false,
                                            inFlightAtStop: atStop, waiter: by != nil)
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
                // Ghost (round 12): the system refused a local card start.
                phones[p].trace.startRefused = true
            } else {
                let card = Card(appearing: server.now, id: id, pushed: false, a: .r,
                                content: Content(e: e, z: false, w: w - 1, end: false),
                                stamp: server.now + phones[p].wallOffset, drawn: renderCard(p, staleWall: stale),
                                drawnWall: server.now + phones[p].wallOffset,
                                staleWall: stale, wallAtWrite: wall, checked: false)
                phones[p].cards.append(card)
                if by == nil { cov.hit("R5.startAfterDeath") }
                // Round 12: written at the start's landing, against the stop the oracle finds in the
                // tap log (never the reducer's), with the start's issue against the Can't's intake.
                if expectedStopLc(p, cfg) != nil {
                    let when = phones[p].trace.startsOutAtStop.contains(id) ? "on its way at the Can't" : "issued after the Can't"
                    phones[p].cardAfterCant = phones[p].cardAfterCant ?? "a local card started after the Can't (\(when))"
                }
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
                traceGone(p, phones[p].cards[i].id)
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
            let rang = v == .cant && phones[p].deliveredRow != nil
            let fired = v == .cant ? cantFirstRemoval(p, cfg, &cov) : false
            phones[p].waiting.append(WaitingTap(lc: lc, value: v, moment: now(p), at: server.now, fired: fired, rang: rang, fromRow: fromRow))
            cov.hit("R5.tapWaitsForStart")
            return
        }
        takeTap(p, lc, v, moment: now(p), at: server.now, fromRow: fromRow, cfg, &cov)
    }

    /// A Can't's first removal (§13.7): before anything else, without the lock or the journal.
    /// Round 6: it records nothing (the durable reminder record changes only with the Can't's
    /// journal append, in `takeTap`), so a process killed right after it leaves `armed`, which the
    /// next pass finds missing and records consumed (R1b, G8). Returns the evidence that it fired.
    /// Round 10: what it removes is the diff's, for the stop it is about to record (under a stop
    /// mark `desired` keeps no request and no row), reached as far as an add on its way.
    @discardableResult
    mutating func cantFirstRemoval(_ p: Int, _ cfg: Config, _ cov: inout Coverage) -> Bool {
        var stopped = self
        stopped.phones[p].stopMark = true
        guard case .now(let a)? = stopped.effectWork(p, cfg, .atOnce, reach: .owned) else { return false }
        let fired = firedEvidence(p)
        removeAtOnce(p, a, cfg, &cov, record: false)
        cov.hit("13.7.firstRemoval")
        return fired
    }

    /// Round 12 ghost: Plain issued the end of these cards (an end intent, a stop's, a call).
    mutating func issueEnds(_ p: Int, _ ids: [Int]) {
        for i in phones[p].cards.indices where ids.contains(phones[p].cards[i].id) { phones[p].cards[i].endIssued = true }
    }

    /// Round 12 ghost, written by the event that takes a card away without Plain's end (a swipe,
    /// Live Activities off, the channel's end): a card of this countdown that Plain had seen in
    /// this boot session and had not ended makes the countdown gone for this boot (§13.4 row 11,
    /// G8). Another countdown's card (the stray) never does.
    mutating func traceGone(_ p: Int, _ id: Int) {
        guard let c = phones[p].cards.first(where: { $0.id == id }), !c.stray, c.traceSeenLc != nil, !c.endIssued else { return }
        phones[p].trace.goneBoot = phones[p].boot
    }

    /// Plain takes a tap: its intake (§13.7), at the moment it arrived.
    mutating func takeTap(_ p: Int, _ lc: Int, _ v: Ans, moment n: Int?, at: Int, fired: Bool = false, rang: Bool = false, fromRow: Bool = false, _ cfg: Config,
                          _ cov: inout Coverage) {
        phones[p].taken.append(lc)
        guard signedInR(p) else {
            phones[p].actions.append(Action(lc: lc, value: v, moment: nil, sent: .ignored))
            cov.hit("tap.staleAccountIgnored")
            return
        }
        let f = fold(p, cfg)
        let postEnd = v == .none && f.held && f.state == .running && n.map { $0 >= f.end } == true
        // Round 12 ghost: unread at intake, from the events this phone had stored at the tap.
        phones[p].tapLog.append(TapRecord(lc: lc, value: v, moment: n, at: at, acct: phones[p].account,
                                          gap: phones[p].historyIncomplete, unreadAtTap: phones[p].stored & 1 == 0, fromRow: fromRow,
                                          takenAt: server.now))
        var firedNow = false
        // Round 12, G8: the delivered row this Can't takes (now, or at its arrival) is its ring.
        let rangNow = rang || (v == .cant && phones[p].deliveredRow != nil)
        if v == .cant {
            // The stop's first removal comes before anything else, without the lock (§13.7): a
            // process killed after it has removed the reminder; one killed before it never took
            // the tap. The second removal, under the lock, catches an add that was in flight.
            firedNow = cantFirstRemoval(p, cfg, &cov)
            // Round 12 ghosts, written by the stop's intake: what is on its way at the stop. An
            // add whose op had begun or whose call is out (its own second check removes what it
            // brings, §13.3), and the local card starts out (R5's late start).
            phones[p].op?.atStop = true
            phones[p].fastOp?.atStop = true
            phones[p].nCalls = phones[p].nCalls.map { $0.markedAtStop() }
            for c in phones[p].aCalls { if case .start(let id, _, _, _, _, _) = c { phones[p].trace.startsOutAtStop.insert(id) } }
            if let id = phones[p].startIntent { phones[p].trace.startsOutAtStop.insert(id) }
            phones[p].stopLc = lc
            phones[p].stopMark = true
            phones[p].stopRemoveOpen = true
            phones[p].stopEndOpen = cardsOfR(p).map(\.id)
            issueEnds(p, phones[p].stopEndOpen)
            if cfg.cantWaitsForStarts {
                // R5 design (b): the first step ends every card of the countdown too, without the
                // lock: the end is the system's once made, so a process killed after it has ended them.
                // The cards are the diff's: those the stop mark ends (row 8a).
                for e in desired(p, cfg).ends where e.rule == "13.4#8a" && !phones[p].aCalls.contains(.end(id: e.id, by: nil)) {
                    pushA(p, .end(id: e.id, by: nil))
                }
                cov.hit("R5.cantEndsCardsFirst")
            }
            cov.hit("13.7.stop")
        }
        phones[p].journal.append(Entry(lc: lc, kind: .tap(v, moment: n, postEnd: postEnd, unread: !f.held)))
        // The Can't's journal append and its reminder record are one write (round 6): an armed
        // reminder it removed is none (a newer In arms it again), or consumed when it had fired.
        // An action on the delivered reminder's row is that reminder's ring (round 12, G8).
        if v == .cant { recordResult(p, .removed(.fired, fired: fired || firedNow, rang: fromRow || rangNow), byOp: false, cfg) }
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
        // The stop's open intents, from the diff's `.stop` scope (§13.7).
        if case .begin(let k, let rule)? = effectWork(p, cfg, .stop) {
            begin(p, k, rule: rule, holder: .fast, cfg, &cov)
            return
        }
        if phones[p].fastRedraw {
            // The tap's (or Hide's) redraw waits for the effect lock, then redraws each card of
            // (a, c) the diff finds not drawing the record, one call each: a call can stall, fail
            // or die like any other.
            if case .begin(let k, let rule)? = effectWork(p, cfg, .redraw) {
                begin(p, k, rule: rule, holder: .fast, cfg, &cov)
                cov.hit(rule)
            } else {
                phones[p].fastRedraw = false
            }
        }
    }

    /// The stop's fast path at its deadline: the effect lock is held by a stalled call, so the
    /// stop removes and ends without it (§13.7). An add in flight checks the stop mark after its
    /// call (§13.3), and a newer In's pass adds again, so acting without the lock is safe.
    /// Round 10: the calls are the diff's (`.stop` scope, reached as far as an add on its way).
    mutating func stopWithoutLock(_ p: Int, _ cfg: Config, _ cov: inout Coverage) {
        loop: while let w = effectWork(p, cfg, .stop, reach: .owned) {
            switch w {
            case .now(let a):
                removeAtOnce(p, a, cfg, &cov)
                phones[p].stopRemoveOpen = false
            case .begin(.cardEnd(let id, _), _):
                phones[p].cards.removeAll { $0.id == id }
                phones[p].seen.removeAll { $0 == id }
                phones[p].stopEndOpen.removeAll { $0 == id }
            default:
                break loop
            }
        }
        phones[p].stopRemoveOpen = false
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
        // Ghost (round 12): iOS fired R's request; with notifications on it rang.
        phones[p].trace.fired = true
        if ph.notifAuth { phones[p].trace.rang = true }
        phones[p].request = nil
        phones[p].chatOpened = false
        phones[p].op?.sawFire = true
        phones[p].fastOp?.sawFire = true
        guard ph.notifAuth else { cov.hit("fire.silentNotificationsOff"); return }
        let serverFold = foldEvents(server.log, stored: (1 << UInt64(server.log.count)) - 1, cfg)
        // Round 12: whether the ring is wrong is the oracle's (`ringWrong`), never the reducer's.
        let bad = ringWrong(p, r, cfg)
        // A wrong ring is exempt only with a witness of a stated ordering (§13.9), each written at
        // its events (round 12): (1) a removal issued and not yet applied; (2) the request came
        // from an add iOS applied after Plain died or was suspended, with no Plain run since; (3)
        // the process died owing its removal, with no Plain run since.
        if let b = bad {
            if ph.trace.removalsOut > 0 {
                phones[p].lateRemovalRings += 1
                cov.hit("R1.1")
            } else if !r.checked {
                phones[p].orphanRings += 1
                cov.hit("R1.2")
            } else if r.diedOwing {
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
            // A record still armed: its request's removal is in flight (a Can't's first removal
            // records nothing, R1b). The sign-out's own result reads it back like any removal.
            recordResult(p, .removed(.fired, fired: firedEvidence(p), rang: false), byOp: false, cfg)
            phones[p].account = .none
            phones[p].signOutOpen = false
            cov.hit("signOut")
        case .now(let a):
            removeAtOnce(p, a, cfg, &cov)
        case .begin(let k, let rule):
            cov.hit(rule)
            begin(p, k, rule: rule, holder: .queue, cfg, &cov)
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
                  rule: "13.4#4", holder: .queue, cfg, &cov)
        }
    }

    /// The durable facts `Answerable` reads, as a ghost for the answer oracle.
    func judgeNow(_ p: Int) -> Judge {
        Judge(stored: phones[p].stored, signedIn: signedInR(p), gap: phones[p].historyIncomplete)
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
            let f = fold(p, cfg)
            if let j = phones[p].tapLog.firstIndex(where: { $0.lc == e.lc }) {
                phones[p].tapLog[j].drained = judgeNow(p)
                // Ghost, from the trace: a read (or its timeout) that began after the tap had
                // finished before it was validated (§13.7), when one was owed.
                phones[p].tapLog[j].readFirst = !signedInR(p) || phones[p].trace.readDone > e.lc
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

    mutating func begin(_ p: Int, _ k: Op.Kind, rule: String, holder: Holder, _ cfg: Config, _ cov: inout Coverage) {
        phones[p].lock = holder
        switch k {
        case .remAdd:
            // The add's fence (§13.3): the marks, checked before the call.
            if phones[p].stopMark || phones[p].nseMark {
                phones[p].lock = nil
                return
            }
            recordIntent(p, k, cfg)
        case .remRemove:
            recordIntent(p, k, cfg)
        case .cardEnd(let id, _):
            // Ghost, from the trace: an unmatched pushed card is ended only by row 8 after a
            // qualifying read (one that began at or after the lc Plain first saw it, and reached
            // its head), by row 8a, by row 8left (left chat), by a stop or by sign-out (§13.4 step 3).
            if let c = phones[p].cards.first(where: { $0.id == id }), c.pushed, c.stray || !fold(p, cfg).held,
               phones[p].trace.fullReadDone < (c.traceSeenLc ?? Int.max),
               !["13.4#8a", "13.4#8left", "signOut.end", "13.7.queueClosesStop"].contains(rule) {
                phones[p].trace.unmatchedEndedEarly = true
            }
            phones[p].ending.append(id)
            issueEnds(p, [id])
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
                    // Ghost, from the trace: an add issued after the record was written consumed (G8).
                    if phones[p].trace.consumed { phones[p].trace.addAfterConsumed = true }
                    phones[p].nCalls.append(.add(interval: interval, redacted: redacted || phones[p].hidden, by: holder,
                                                 at: server.now, end: f.end, atStop: o.atStop))
                    phones[p].remFire = server.now + interval
                    o.phase = 1
                } else {
                    o.failed = true
                    o.phase = 2
                    cov.hit("13.3.addTooLate")
                }
            case .remRemove(_, _, let delivered, _):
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
                let landed = pending(p)
                recordResult(p, .added(pending: landed, failed: o.failed, fired: o.sawFire || firedEvidence(p)), byOp: true, cfg)
                if landed {
                    if phones[p].everArmed { cov.hit("13.3#7") }
                    phones[p].everArmed = true
                    cov.hit("13.3#1")
                } else if o.failed {
                    // A failed add (an error, notifications off): nothing pending, nothing fired.
                    cov.hit("13.3.addFailed")
                }
                // The second check after the call (§13.3): the same diff, its removals made at once
                // (a mark, a ring while the add was out, a +5 stored meanwhile, Wants ended by a
                // sign-out, a block or a leave).
                if case .now(let a)? = effectWork(p, cfg, .atOnce) {
                    cov.hit(a.why.afterAddRule)
                    removeAtOnce(p, a, cfg, &cov)
                }
                // The second check ran: this request has been seen by a running Plain.
                phones[p].request?.checked = true
                phones[p].request?.waiter = false
            case .remRemove(let rb, let stop, _, let andThen):
                recordResult(p, .removed(rb, fired: o.sawFire, rang: phones[p].deliveredRow != nil), byOp: true, cfg)
                if phones[p].rem == .consumed {
                    cov.hit(rb == .consumed ? "13.3.graceConsumed" : "13.3#5")
                } else {
                    cov.hit(andThen == nil ? "13.3#3" : "13.3#2")
                }
                if stop { phones[p].stopRemoveOpen = false }
                if let t = andThen, phones[p].rem == .none {
                    next = Op(kind: .remAdd(fire: t.fire, redacted: t.redacted), atStop: o.atStop)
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
                    // Ghost (round 12): the verification, from the card as it is at its read-back.
                    phones[p].cards[i].verifiedAtStart = phones[p].cards[i].content.w == w
                    if phones[p].cards[i].content.w == w {
                        phones[p].verified.append(id)
                        cov.hit("13.4#2")
                    } else {
                        cov.hit("13.4.unverified")
                    }
                    phones[p].seen.append(id)
                    if phones[p].cards[i].seenLc == nil { phones[p].cards[i].seenLc = phones[p].nextLc }
                    // Ghost: the trace records the moment Plain first saw it.
                    if phones[p].cards[i].traceSeenLc == nil { phones[p].cards[i].traceSeenLc = phones[p].nextLc }
                }
                phones[p].startIntent = nil
                // The start's second check (§13.3: a stop mark is checked before and after every
                // card start): when the diff ends this card by its mark (row 8a), the end follows
                // under the same lock.
                if desired(p, cfg).ends.contains(where: { $0.id == id && $0.rule == "13.4#8a" }) {
                    next = Op(kind: .cardEnd(id, stop: false))
                    phones[p].ending.append(id)
                    issueEnds(p, [id])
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
                if case .remAdd = n.kind {
                    // The add's fence: the marks, checked before the call.
                    if phones[p].stopMark || phones[p].nseMark {
                        release(p, holder)
                        return
                    }
                    recordIntent(p, n.kind, cfg)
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
            if server.failed || f.senderLeft || (!knowsAccepted && n >= c.e) { return .some(nil) }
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

    /// S's reminder record, the same three writers as R's phones (Effects.swift): the intent as a
    /// call is issued, its result, and the read-back. S's calls are instant (`SenderOp`).
    mutating func senderIntent(_ op: SenderOp) {
        sender.rem = switch op {
        case .add(let fire, _): .arming(fire: fire)
        case .remove: .removing(decidedConsumed: false)
        }
    }

    mutating func senderResult(_ op: SenderOp) {
        sender.rem = sender.request != nil ? .armed : .none
    }

    /// The read-back: an armed request no longer pending that Plain did not remove fired (G8).
    mutating func senderReadBack() {
        if sender.rem == .armed, sender.request == nil { sender.rem = .consumed }
    }

    mutating func senderStep(_ cfg: Config, _ cov: inout Coverage) {
        senderReadBack()
        if let c = senderCardWork(cfg) {
            cov.hit(c == nil ? "sender.cardEnded" : sender.card == nil ? "sender.cardStarted" : "sender.cardRetimed")
            sender.card = c
            return
        }
        guard let w = senderWork(cfg) else { return }
        senderIntent(w)
        switch w {
        case .add(let fire, let names):
            sender.request = SenderRequest(fire: fire, names: names)
            cov.hit("sender.add")
        case .remove(let r):
            // A replace is a removal and an add under one identifier.
            sender.request = r
            cov.hit(r == nil ? "sender.remove" : "sender.replace")
        }
        senderResult(w)
    }

    mutating func senderFire(_ cfg: Config, _ cov: inout Coverage) {
        guard let r = sender.request else { return }
        if senderRuns && !senderWants(cfg) { sender.badRing = "S rang for a change it had processed" }
        if sender.rings >= 1 { sender.badRing = "S rang twice" }
        sender.rings += 1
        sender.request = nil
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
