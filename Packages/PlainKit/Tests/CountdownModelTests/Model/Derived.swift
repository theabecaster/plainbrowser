// Everything a phone computes from its durable facts (G14): the fold, the effective answer, the
// selection, the predicates of §13.6 and the App Group record. Pure functions of the world.

extension World {
    static func initial(_ cfg: Config) -> World {
        var w = World()
        if cfg.strayStart { w.server.strayInFlight = [true, true] }
        if cfg.senderPhone {
            // S tapped send at server time 0: a provisional card, the send not yet answered.
            w.server.accepted = false
            w.sender.card = SenderCard(e: cfg.duration, provisional: true)
            return w
        }
        w.sender = SenderPhone(app: .dead, card: nil)
        if cfg.tierB {
            w.server.contents = [Content(e: cfg.duration + cfg.serverEndDelta, z: false, w: 0, end: false)]
            w.server.startInFlight = [true, true]
            w.server.contentInFlight = [1, 1]
        }
        return w
    }

    // MARK: Clock (G2)

    /// The server now phone `p` uses: the projection, never below the used high-water mark.
    /// Nil without a sample from this boot session.
    func now(_ p: Int) -> Int? {
        let ph = phones[p]
        guard ph.sampled else { return nil }
        return max(server.now + ph.skew, ph.mark)
    }

    func fold(_ p: Int, _ cfg: Config) -> Fold {
        foldEvents(server.log, stored: phones[p].stored, cfg)
    }

    /// Running on this phone: held, not cancelled, replaced or unsent, and server now < end.
    func running(_ p: Int, _ cfg: Config) -> Bool {
        let f = fold(p, cfg)
        guard f.held, f.state == .running, let n = now(p) else { return false }
        return n < f.end
    }

    /// Not known to have ended: running, or no sample to tell (G2).
    func notEnded(_ p: Int, _ cfg: Config) -> Bool {
        let f = fold(p, cfg)
        guard f.held, f.state == .running else { return false }
        guard let n = now(p) else { return true }
        return n < f.end
    }

    // MARK: Answers (§13.2)

    /// An action's outcome, derived from what it did and what the fold holds.
    func outcome(_ p: Int, _ a: Action, _ f: Fold) -> Outcome {
        // Its self copy, matched by `lc`, settles it whatever the outbox recorded (a lost reply,
        // a local drop after the server took it).
        if a.sent != .refused, a.sent != .ignored,
           let k = server.log.firstIndex(where: { if case .answer(_, let q, let l) = $0.kind { q == p && l == a.lc } else { false } }),
           phones[p].stored & (1 << UInt64(k)) != 0 {
            if f.counted & (1 << UInt64(k)) != 0 { return .landed }
            return a.postEnd ? .ignored : .late
        }
        switch a.sent {
        case .queued, .inFlight: return .pending
        case .refused: return .refused
        case .dropped: return .late
        case .ignored: return .ignored
        case .sent(let seq):
            guard phones[p].stored & (1 << UInt64(seq)) != 0 else { return .pending }
            // Its self copy is stored: landed when the fold counted it. Accepted at or after the
            // end it is not in the fold: the same outcome as a drop at the end ("late").
            if f.counted & (1 << UInt64(seq)) != 0 { return .landed }
            return a.postEnd ? .ignored : .late
        }
    }

    /// L: the latest answer action (highest `lc`) that can be L.
    func latestAction(_ p: Int, _ f: Fold) -> Action? {
        phones[p].actions.last { a in
            let o = outcome(p, a, f)
            // A tap on a countdown not read yet counts at once too: every effect also needs the
            // countdown held (Eligible), so only the selection reads it before the read.
            if o == .ignored { return false }
            if a.postEnd && o == .pending { return false }
            // A late one that cannot show it was made before the end (no moment, or at or after
            // the end) answers nothing: the answer before it stands.
            if o == .late, !(a.moment.map { $0 < f.end } ?? false) { return false }
            return true
        }
    }

    enum Source: Hashable { case none, action(Int), fold(Int), tap(Int) }

    /// The effective answer (§13.2), one rule whether running or ended.
    func effective(_ p: Int, _ cfg: Config) -> (Ans, Source) {
        let f = fold(p, cfg)
        if let l = latestAction(p, f) {
            switch outcome(p, l, f) {
            case .pending:
                return (l.value, .action(l.lc))
            case .late:
                if let m = l.moment, m < f.end,
                   !(f.answerSeq != nil && f.answerPhone != p && f.answerAt > m) {
                    return (l.value, .action(l.lc))
                }
            default:
                break
            }
        }
        guard let seq = f.answerSeq else { return (.none, .none) }
        return (f.answer, .fold(seq))
    }

    /// A lift (G11): the effective answer is an In or Late made here after the cut.
    func lifted(_ p: Int, _ cfg: Config) -> Bool {
        guard let cut = phones[p].cutLc else { return true }
        let (v, src) = effective(p, cfg)
        guard v.isInOrLate else { return false }
        switch src {
        case .action(let lc): return lc > cut
        case .fold:
            let f = fold(p, cfg)
            return f.answerPhone == p && f.answerLc > cut
        default: return false
        }
    }

    /// The selection every surface shows (§13.7): the newest unsettled tap; else none on a
    /// suppressed running countdown without a lift; else the effective answer.
    func selection(_ p: Int, _ cfg: Config) -> (Ans, Source) {
        for e in phones[p].journal.reversed() {
            if case .tap(let v, _, _, _) = e.kind { return (v, .tap(e.lc)) }
        }
        if phones[p].cutLc != nil, !lifted(p, cfg), notEnded(p, cfg) { return (.none, .none) }
        return effective(p, cfg)
    }

    /// A local stop holds (§13.7).
    func stopActive(_ p: Int) -> Bool { phones[p].stopLc != nil }

    // MARK: Predicates (§13.6)

    func signedInR(_ p: Int) -> Bool { phones[p].account == .r && !phones[p].signOutOpen }

    /// Answerable (§13.6): signed in, a member, the sender not blocked, the countdown not void,
    /// cancelled, replaced or unsent, above any Delete Conversation, history complete.
    func answerable(_ p: Int, _ cfg: Config) -> Bool {
        let f = fold(p, cfg)
        return signedInR(p) && f.held && f.state == .running && !phones[p].blocked
            && f.member && !f.deleted && !f.void && !phones[p].historyIncomplete
    }

    func eligible(_ p: Int, _ cfg: Config) -> Bool {
        answerable(p, cfg) && lifted(p, cfg)
    }

    func asked(_ p: Int, _ cfg: Config) -> Bool {
        effective(p, cfg).0.isInOrLate && !stopActive(p)
    }

    func wants(_ p: Int, _ cfg: Config) -> Bool { eligible(p, cfg) && asked(p, cfg) }

    func armable(_ p: Int, _ cfg: Config) -> Bool {
        guard wants(p, cfg), phones[p].notifAuth, let n = now(p), phones[p].rem != .consumed else { return false }
        let f = fold(p, cfg)
        return n < f.end && f.end - n >= cfg.minLeadReminder
    }

    func gone(_ p: Int) -> Bool { phones[p].goneBoot == phones[p].boot }

    func beforeSettle(_ p: Int, _ cfg: Config) -> Bool {
        guard let n = now(p) else { return true }
        return n < fold(p, cfg).end + cfg.settleAfter
    }

    func cardKept(_ p: Int, pushed: Bool, _ cfg: Config) -> Bool {
        eligible(p, cfg) && effective(p, cfg).0 != .cant && !stopActive(p)
            && (asked(p, cfg) || (pushed && !phones[p].muted))
            && beforeSettle(p, cfg) && !gone(p)
    }

    /// R's cards for this countdown (a stray card is another countdown's).
    func cardsOfR(_ p: Int) -> [Card] { phones[p].cards.filter { $0.a == .r && !$0.stray } }

    func cardStartable(_ p: Int, _ cfg: Config) -> Bool {
        guard cardKept(p, pushed: false, cfg), let n = now(p) else { return false }
        let f = fold(p, cfg)
        return n < f.end && f.end - n >= cfg.minLeadCard && phones[p].app == .foreground && phones[p].laAuth
            && !phones[p].startRefused
            && cardsOfR(p).isEmpty && phones[p].cards.count < 2
    }

    // MARK: The App Group record (G9) and what a card draws

    func computeRecord(_ p: Int, _ cfg: Config, rev: Int) -> Record {
        let ph = phones[p]
        return Record(rev: rev, words: ph.hidden ? .redacted : .full, sel: selection(p, cfg).0,
                      buttons: running(p, cfg) && answerable(p, cfg), offset: serverMinusWall(p) ?? 0)
    }

    /// Plain's server-to-wall offset (G2): server now as Plain uses it, minus the wall clock.
    func serverMinusWall(_ p: Int) -> Int? {
        guard let n = now(p) else { return nil }
        return n - (server.now + phones[p].wallOffset)
    }

    /// The `staleDate` Plain writes for an end: the end on this phone's wall clock.
    func staleWallFor(_ p: Int, _ e: Int) -> Int? {
        serverMinusWall(p).map { e - $0 }
    }

    /// What the Lock Screen shows with no process running: the buttons it was last drawn with,
    /// until a content at zero lands. The system does not redraw at the `staleDate` (§9.1 P2c), so
    /// the stale date hides nothing here; device check C15 asks whether a screen wake does.
    func showsButtons(_ p: Int, _ c: Card) -> Bool {
        c.drawn.buttons && !c.content.z
    }

    /// The record's content without its revision, to tell whether a write changes it.
    func recordMatches(_ p: Int, _ cfg: Config) -> Bool {
        guard let r = phones[p].record else { return false }
        return r == computeRecord(p, cfg, rev: r.rev)
    }

    /// What a card's view draws when it is drawn now: the record, and no buttons once the card
    /// is stale (`isStale`: the wall clock at or past its `staleDate`, §13.9). The system does not
    /// redraw at the stale date by itself (P2c); any draw after it hides the buttons.
    func renderCard(_ p: Int, staleWall: Int) -> Drawn {
        var d = render(p)
        if server.now + phones[p].wallOffset >= staleWall { d.buttons = false }
        return d
    }

    func render(_ p: Int) -> Drawn {
        let ph = phones[p]
        guard ph.unlocked, let r = ph.record else { return .generic }
        return Drawn(rev: r.rev, words: r.words, sel: r.sel, buttons: r.buttons, offset: r.offset)
    }

    // MARK: Reminder helpers (§13.3)

    /// The request's fire moment as Plain reads it: true fire time in this phone's server time.
    /// Plain reads it through the same clock it uses for now (the projection, held by the mark),
    /// so a request set for the end reads as the end.
    func fireView(_ p: Int) -> Int? {
        guard let r = phones[p].request, let n = now(p) else { return nil }
        return r.fire + (n - server.now)
    }

    func due(_ p: Int) -> Bool {
        guard let fv = fireView(p), let n = now(p) else { return false }
        return fv <= n || phones[p].request?.dueOpen == true
    }
}
