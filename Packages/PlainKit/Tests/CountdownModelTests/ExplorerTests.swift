import Foundation
import PlainTestSupport
import Testing

/// The countdown model's gate: every property holds in every state the explorer reaches, from
/// each seed, in each scenario, both ways for device check C14 (f). A failure prints the shortest
/// trace that reached it. See Model/World.swift.
struct ExplorerTests {
    /// Scenarios narrow the alphabet so the bounded search goes deep where it matters; the
    /// random walks use every event.
    static func scenarios() -> [(String, Config)] {
        var out: [(String, Config)] = []
        for lateStart in [true, false] {
            var answers = Config()
            answers.tierB = false
            answers.families = [.tick, .sender, .deliver, .tap, .appStep, .fast, .dispatch, .refuse, .fire, .crash, .launch]
            answers.senderEvents = [.extend, .cancel]
            answers.tapValues = [.inn, .cant, .none]
            answers.individualDelivery = false
            answers.phoneOneFull = false
            answers.budget = Budget(taps: 3, senderChanges: 1, crashes: 1, refusals: 1)
            out.append(("answers", answers))

            var reminders = Config()
            reminders.tierB = false
            reminders.families = [.tick, .sender, .deliver, .tap, .appStep, .fast, .nse, .fire, .drop, .crash, .launch, .sample, .hide, .reboot, .unlock]
            reminders.senderEvents = [.extend, .cancel]
            reminders.tapValues = [.inn, .cant]
            reminders.phoneOneFull = false
            reminders.budget = Budget(taps: 2, senderChanges: 2, crashes: 1, reboots: 1, samples: 1, hides: 1, drops: 1, nse: 2)
            out.append(("reminders", reminders))

            var cards = Config()
            cards.lateStartGetsStoredEnd = lateStart
            cards.strayStart = true
            cards.families = [.tick, .sender, .deliver, .start, .content, .tap, .appStep, .fast, .swipe, .crash, .launch, .background, .reboot, .unlock, .wallJump, .hide]
            cards.senderEvents = [.extend, .cancel, .deleted]
            cards.tapValues = [.inn, .cant]
            cards.individualDelivery = false
            cards.phoneOneFull = false
            cards.budget = Budget(taps: 1, senderChanges: 1, crashes: 1, reboots: 1, wallJumps: 1, hides: 1, swipes: 1)
            out.append(("cards", cards))

            var people = Config()
            people.lateStartGetsStoredEnd = lateStart
            people.families = [.tick, .sender, .deliver, .start, .content, .tap, .appStep, .fast, .signOut, .block, .mute, .dispatch]
            people.senderEvents = [.cancel]
            people.tapValues = [.inn, .cant]
            people.individualDelivery = false
            people.phoneOneFull = false
            people.budget = Budget(taps: 2, senderChanges: 1, signOuts: 1, blocks: 1, mutes: 1)
            out.append(("people", people))

            var members = Config()
            members.lateStartGetsStoredEnd = lateStart
            members.families = [.tick, .member, .deliver, .start, .content, .tap, .appStep, .fast, .fire, .crash, .launch,
                                .background, .suspend, .fail, .auth]
            members.senderEvents = []
            members.tapValues = [.inn, .cant]
            members.individualDelivery = false
            members.phoneOneFull = false
            members.budget = Budget(taps: 2, crashes: 1, failures: 1, membership: 2, suspends: 1, auth: 1)
            out.append(("members, failures, suspension", members))
        }
        var sender = Config()
        sender.tierB = false
        sender.senderPhone = true
        sender.families = [.tick, .send, .sphone, .sender, .deliver, .tap, .appStep, .fast, .dispatch, .fire, .crash, .launch]
        sender.senderEvents = [.extend, .cancel, .leave, .rejoin, .blockR]
        sender.tapValues = [.inn, .late, .cant]
        sender.individualDelivery = false
        sender.phoneOneFull = false
        sender.budget = Budget(taps: 2, senderChanges: 1, crashes: 1)
        out.append(("sender", sender))
        var void = Config()
        void.tierB = false
        void.voidCountdown = true
        void.families = [.tick, .deliver, .tap, .appStep, .fast, .dispatch, .fire, .crash, .launch]
        void.senderEvents = []
        void.tapValues = [.inn, .cant]
        void.individualDelivery = false
        void.phoneOneFull = false
        void.budget = Budget(taps: 3, crashes: 1)
        out.append(("void", void))
        // The two tier A scenarios do not depend on C14 (f): keep one copy of each.
        var seen = Set<String>()
        return out.filter { seen.insert("\($0.0)\($0.1.tierB ? "\($0.1.lateStartGetsStoredEnd)" : "")").inserted }
            .map { ("\($0.0)\($0.1.tierB && !$0.1.lateStartGetsStoredEnd ? " (C14 f fails)" : "")", $0.1) }
    }

    /// Three caps (docs/testing.md, "The countdown model"), chosen only by PLAIN_COUNTDOWN_MODEL,
    /// never by PLAIN_SLOW_TESTS: smoke by default, in tiers 1 and 2 and in tier 3's package run;
    /// full (`full`, about an hour) as its own build job of `check.sh --all` on test Mac 2; slow
    /// (`slow`, hours) only by hand.
    enum Cap { case smoke, full, slow }
    static let cap: Cap = switch ProcessInfo.processInfo.environment["PLAIN_COUNTDOWN_MODEL"] {
        case "full": .full
        case "slow": .slow
        default: .smoke
    }
    static let maxDepth = cap == .slow ? 12 : 10
    static let maxStates = switch cap { case .slow: 8_000_000; case .full: 2_000_000; case .smoke: 150_000 }
    /// Every seed of every scenario is searched completely at least this deep.
    static let minDepth = switch cap { case .slow: 7; case .full: 6; case .smoke: 4 }
    /// Random walks per seed, scaled the same way.
    static func walks(_ full: Int) -> Int { switch cap { case .slow: full * 5; case .full: full; case .smoke: full / 10 } }

    @Test("bounded exhaustive search: every property holds", arguments: 0..<10)
    func exhaustive(_ index: Int) {
        let (name, cfg) = Self.scenarios()[index]
        for (seedName, seed, prefix) in Explorer.seeds(cfg) {
            let r = Explorer.deepen("\(name) from \(seedName)", cfg, from: seed, prefix: prefix, maxDepth: Self.maxDepth,
                                    maxStates: Self.maxStates)
            print(r)
            #expect(r.failures.isEmpty, "\(r)")
            #expect(r.completeDepth >= Self.minDepth, "\(r)")
        }
    }

    static let walkBudget = Budget(taps: 4, senderChanges: 3, crashes: 2, reboots: 1, samples: 3, wallJumps: 2, hides: 2,
                                   signOuts: 1, blocks: 1, mutes: 1, swipes: 2, drops: 1, refusals: 1, nse: 3,
                                   failures: 2, membership: 2, suspends: 2, auth: 2)

    /// 0: C14 (f) holds; 1: it fails; 2: with S's sending phone.
    @Test("random walks over every event family: every property holds", arguments: 0..<3)
    func randomWalks(_ variant: Int) {
        do {
            let lateStart = variant != 1
            var cfg = Config()
            cfg.lateStartGetsStoredEnd = lateStart
            cfg.senderPhone = variant == 2
            cfg.strayStart = true
            cfg.tapValues = [.inn, .late, .cant, .none]
            cfg.budget = Self.walkBudget
            for (seedName, seed, prefix) in Explorer.seeds(cfg) {
                let label = variant == 2 ? " (with S's phone)" : lateStart ? "" : " (C14 f fails)"
                let r = Explorer.walks("random from \(seedName)\(label)", cfg, from: seed,
                                       prefix: prefix, walks: Self.walks(4_000), length: 60,
                                       seed: 0xC0FFEE &+ UInt64(seedName.count))
                print(r)
                #expect(r.failures.isEmpty, "\(r)")
            }
        }
    }

    /// Owner, 2026-12-11: "after a Can't, no countdown card may appear on that person's Lock
    /// Screen". The property `noCardAfterCant` on three designs, from every seed, the bounded
    /// search and random walks: 0, round 4 as it was (it must fail); 1, design (b) with local
    /// cards only (tier A: it must hold); 2, design (b) with the server's push-to-start (tier B: it
    /// must hold with R5's bound, owner-accepted 2026-12-11: a pushed card that lands after the
    /// Can't is ended by the first finished pass of Plain).
    @Test("R5: no card after Can't, three designs", arguments: 0..<3)
    func noCardAfterCant(_ variant: Int) {
        var cfg = Config()
        cfg.cantWaitsForStarts = variant != 0
        cfg.tierB = variant == 2
        cfg.families = [.tick, .sender, .deliver, .start, .content, .tap, .appStep, .fast, .crash, .launch, .background,
                        .suspend, .reboot, .unlock, .fail]
        cfg.senderEvents = [.extend, .cancel]
        cfg.tapValues = [.inn, .cant]
        cfg.individualDelivery = false
        cfg.phoneOneFull = false
        cfg.budget = Budget(taps: 2, senderChanges: 1, crashes: 1, reboots: 1, failures: 1, suspends: 1)
        var traces: [String] = []
        var others: [String] = []
        for (seedName, seed, prefix) in Explorer.seeds(cfg) {
            let d = Explorer.deepen("R5 design \(variant) from \(seedName)", cfg, from: seed, prefix: prefix,
                                    maxDepth: Self.maxDepth, maxStates: Self.maxStates)
            var walkCfg = cfg
            walkCfg.budget = Self.walkBudget
            let w = Explorer.walks("R5 design \(variant) walks from \(seedName)", walkCfg, from: seed, prefix: prefix,
                                   walks: Self.walks(4_000), length: 60, seed: 0xCA27 &+ UInt64(seedName.count))
            for r in [d, w] {
                print(r)
                for (name, (f, trace)) in r.failures {
                    let line = f.detail + ": " + trace.map(\.description).joined(separator: " | ")
                    if name == "noCardAfterCant" { traces.append(line) } else { others.append("\(name): \(line)") }
                }
            }
        }
        #expect(others.isEmpty, "other properties failed: \(others)")
        switch variant {
        case 0: #expect(!traces.isEmpty, "round 4 should fail noCardAfterCant")
        default: #expect(traces.isEmpty, "design (b), variant \(variant): \(traces)")
        }
    }

    /// L7 and L8 (round 8, lead 2026-12-11): a modified sender's client whose server part
    /// disagrees with the encrypted part: changes with no server part (an extension the server
    /// never sees, a cancel or a replacement while its channel keeps running), or another end
    /// (later, earlier). The smallest population that shows the class, beside the main scenarios.
    /// Pushed cards show only the server's contents (`pushedTimeFromServer`, `phonesConverge`
    /// against the row); the bubble, reminder and local card follow the encrypted fold; Plain ends
    /// the pushed card when the fold stops it (`cardOnlyWhileKept`), the channel running or not.
    static func modifiedScenarios() -> [(String, Config)] {
        [("changes without a server part", Modified.encryptedOnlyChanges),
         ("server end later", .serverEnd(1)), ("server end earlier", .serverEnd(-1))].map { name, m in
            var cfg = Config()
            cfg.modified = m
            cfg.families = [.tick, .sender, .deliver, .start, .content, .tap, .appStep, .fast, .fire, .crash, .launch]
            cfg.senderEvents = m == .encryptedOnlyChanges ? [.extend, .cancel, .replace] : [.extend, .cancel]
            cfg.tapValues = [.inn, .cant]
            cfg.individualDelivery = false
            cfg.phoneOneFull = false
            cfg.budget = Budget(taps: 1, senderChanges: 1, crashes: 1)
            return ("modified client: \(name)", cfg)
        }
    }

    @Test("L7, L8: a modified sender's client, every property holds", arguments: 0..<3)
    func modifiedClient(_ index: Int) {
        let (name, cfg) = Self.modifiedScenarios()[index]
        for (seedName, seed, prefix) in Explorer.seeds(cfg) {
            let r = Explorer.deepen("\(name) from \(seedName)", cfg, from: seed, prefix: prefix, maxDepth: Self.maxDepth,
                                    maxStates: Self.maxStates)
            print(r)
            #expect(r.failures.isEmpty, "\(r)")
            #expect(r.completeDepth >= Self.minDepth, "\(r)")
            var walkCfg = cfg
            walkCfg.budget = Self.walkBudget
            walkCfg.families = Set(Family.allCases).subtracting([.send, .sphone])
            walkCfg.senderEvents = cfg.senderEvents
            let w = Explorer.walks("\(name) walks from \(seedName)", walkCfg, from: seed, prefix: prefix,
                                   walks: Self.walks(1_000), length: 60, seed: 0x1781 &+ UInt64(seedName.count))
            print(w)
            #expect(w.failures.isEmpty, "\(w)")
        }
    }

    @Test("every modeled row of §13.3 and §13.4 is reached")
    func coverage() {
        var hits = Set<String>()
        for (_, cfg) in Self.scenarios() {
            // The scenario's own alphabet reaches deep rows; every family reaches the rest.
            // Two random seeds per start, so a rare ordering (R5's waiting tap) is reached by the
            // walks, not by one seed's luck (round 10).
            for (seedName, seed, prefix) in Explorer.seeds(cfg) {
                for rng: UInt64 in [11, 101] {
                    let r = Explorer.walks("coverage", cfg, from: seed, prefix: prefix, walks: 3_000, length: 60,
                                           seed: rng &+ UInt64(seedName.count))
                    hits.formUnion(r.coverage.hits)
                }
            }
            var all = cfg
            all.families = Set(Family.allCases)
            all.senderEvents = Set(SenderEvent.allCases)
            all.tapValues = [.inn, .late, .cant, .none]
            all.memberEvents = Set(MemberEvent.allCases)
            all.individualDelivery = true
            all.phoneOneFull = true
            all.budget = Self.walkBudget
            for (seedName, seed, prefix) in Explorer.seeds(all) {
                let r = Explorer.walks("coverage", all, from: seed, prefix: prefix, walks: 3_000, length: 60,
                                       seed: 7 &+ UInt64(seedName.count))
                hits.formUnion(r.coverage.hits)
            }
        }
        // Every tag reached, so a restructure can show it kept them all (round 10).
        print("coverage reached: " + hits.sorted().joined(separator: " "))
        // Round 8: the orderings Codex round 7 found unreachable are reached.
        let missing = (Rules.branches + ["G11.leaveCutAtStore", "signOut.journalTapLost", "13.7.readCrossesZero",
                                             "13.3.dueWindow", "13.7.rowActionAnsweredNothing", "13.4.startRetriedAtForeground",
                                             "13.7.readOlderThanTap", "R5.tapWaitsForStart", "R5.waitingTapTaken",
                                             // Round 11: the obligations, the timeout's attempt, the account's settings.
                                             "13.4.unmatchedOwesRead", "13.7.timeoutLeavesNewerTap", "G11.blockCutAtStore",
                                             "account.blockSynced", "account.hideSynced", "account.muteSynced",
                                             // Round 12: a read before S's send is accepted.
                                             "read.beforeAccept"])
            .filter { !hits.contains($0) }
        #expect(missing.isEmpty, "never reached: \(missing)")
    }

    /// Round 11 (Codex round 10): a read's timeout covers only the taps its own read began after.
    /// The end is 3. At 2 a Can't starts a read; S extends the end to 5 and this phone has not
    /// stored it; at 3 the person taps In; the older read times out. The In must wait for a read
    /// of its own, which brings the +5, so it counts: never judged against the end of 3.
    @Test("a timed-out read never validates a tap made after it began")
    func timeoutBelongsToItsRead() {
        var cfg = Self.scenarios()[0].1
        cfg.budget = Self.walkBudget
        var (_, w, _) = Explorer.seeds(cfg)[1]
        var cov = Coverage()
        func go(_ e: Ev) {
            #expect(w.enabled(cfg).contains(e), "\(e) is not enabled")
            w.apply(e, cfg, &cov)
        }
        // The instant work a running Plain does before time moves (no read, no timeout).
        func settle() {
            while let e = w.enabled(cfg).first(where: { e in
                switch e { case .appStep, .fastStep, .nApply, .aApply: true; default: false }
            }) { w.apply(e, cfg, &cov) }
        }
        settle(); go(.tick); settle(); go(.tick); settle()
        go(.tap(0, .cant)); settle()
        go(.readStart(0)); settle()
        go(.extend); settle()
        go(.tick); settle()
        let lc = w.phones[0].nextLc
        go(.tap(0, .inn)); settle()
        go(.readTimeout(0)); settle()
        #expect(w.phones[0].journal.contains { $0.lc == lc }, "the In was validated by the older read's timeout")
        let (done, finished) = w.completed(cfg)
        #expect(finished)
        #expect(done.phones[0].actions.first { $0.lc == lc }?.sent != .ignored, "the In was judged against the old end")
        #expect(done.selection(0, cfg).0 == .inn)
        #expect(done.alwaysFailures(cfg).isEmpty && done.eventualFailures(cfg).isEmpty)
    }

    /// Round 12 (Codex round 11, class 1): an obligation never waits on a fact that does not bear
    /// on it. Another countdown's card sits on R's phone and S's send fails: a read still runs (it
    /// returns no event) and ends the card (row 8). With the read the card owes taken away (the
    /// reducer's `seenLc` cleared), `unmatchedCardEnds` fails.
    @Test("an unmatched card ends when S's send failed")
    func strayEndsWhenSendFails() {
        guard var cfg = Self.scenarios().first(where: { $0.1.senderPhone })?.1 else {
            Issue.record("no scenario with S's phone")
            return
        }
        cfg.strayStart = true
        cfg.budget = Self.walkBudget
        var all = cfg
        all.families = Set(Family.allCases)
        var w = World.initial(cfg)
        var cov = Coverage()
        w.apply(.sendFailed, all, &cov)
        w.apply(.deliverStray(0), all, &cov)
        if !w.phones[0].unlocked { w.apply(.unlock(0), all, &cov) }
        if w.phones[0].app != .foreground { w.apply(.launch(0), all, &cov) }
        // Plain sees the card (its pass), no read yet.
        while w.enabled(all).contains(.appStep(0)) { w.apply(.appStep(0), all, &cov) }
        #expect(w.phones[0].cards.contains { $0.stray && $0.traceSeenLc != nil }, "Plain never saw the card")
        #expect(w.readOwed(0, cfg), "no read is owed for the card")
        #expect(!w.quiescentFailures(0, cfg).contains { $0.property == "unmatchedCardEnds" })
        let (done, finished) = w.completed(cfg)
        #expect(finished)
        let strayLeft = done.phones[0].cards.contains { $0.stray }
        #expect(!strayLeft, "the card stayed after S's send failed")
        #expect(done.alwaysFailures(cfg).isEmpty && done.eventualFailures(cfg).isEmpty,
                "\(done.alwaysFailures(cfg) + done.eventualFailures(cfg))")
        var broken = w
        for i in broken.phones[0].cards.indices { broken.phones[0].cards[i].seenLc = nil }
        #expect(broken.quiescentFailures(0, cfg).contains { $0.property == "unmatchedCardEnds" })
    }

    /// Round 12 (Codex round 11, class 2): the properties read facts written at events, never a
    /// decision of the reducer. From a held countdown with an In, a reminder and a card: a reducer
    /// that decides the card gone with nothing taken away, or the reminder consumed with no cause,
    /// fails `cardWhileStartable`, `reminderWhileWanted` and `consumedStaysConsumed`.
    @Test("a reducer's own decision never excuses a property")
    func ghostFactsNotDecisions() {
        var cfg = Self.scenarios()[0].1
        cfg.budget = Self.walkBudget
        let (_, w, _) = Explorer.seeds(cfg)[2]
        #expect(w.phones[0].request != nil && !w.cardsOfR(0).isEmpty, "the seed has no reminder or no card")
        let names = Set(w.quiescentFailures(0, cfg).map(\.property))
        #expect(!names.contains("cardWhileStartable") && !names.contains("reminderWhileWanted"))
        var gone = w
        gone.phones[0].cards.removeAll()
        gone.phones[0].goneBoot = gone.phones[0].boot
        #expect(gone.quiescentFailures(0, cfg).contains { $0.property == "cardWhileStartable" })
        var consumed = w
        consumed.phones[0].request = nil
        consumed.phones[0].rem = .consumed
        consumed.phones[0].traceRem(.consumed, cause: consumed.consumeCause(0, cfg))
        #expect(consumed.quiescentFailures(0, cfg).contains { $0.property == "reminderWhileWanted" })
        #expect(consumed.alwaysFailures(cfg).contains { $0.property == "consumedStaysConsumed" })
    }

    /// Round 12b (lead): the stop's exemptions in `stopActsAtOnce` and `noCardAfterCant` are
    /// facts written at events, never the reducer's stop intents. From a held countdown with an
    /// In, a reminder and a card, a Can't, then Plain suspended: a reducer that makes the stop's
    /// removal and ends passes; one that skips the removal, or the card's end, keeps its own stop
    /// intent open (the exemption of round 11) and still fails the property.
    @Test("a stop's exemptions are facts written at events")
    func stopExemptionsFromEvents() {
        var cfg = Self.scenarios()[0].1
        cfg.budget = Self.walkBudget
        var all = cfg
        all.families = Set(Family.allCases)
        let (_, seed, _) = Explorer.seeds(cfg)[2]
        let seedReady = seed.phones[0].request != nil && !seed.cardsOfR(0).isEmpty && seed.runs(0)
        #expect(seedReady, "the seed has no reminder, no card, or Plain is not running")
        var cov = Coverage()
        var w = seed
        w.apply(.tap(0, .cant), all, &cov)
        let stopped = w.expectedStop(0, cfg)
        #expect(stopped, "the Can't was not taken")
        func stopFailures(_ x: World) -> [Failure] { x.alwaysFailures(cfg).filter { $0.property == "stopActsAtOnce" } }
        var ok = w
        ok.apply(.suspend(0), all, &cov)
        let okFailures = stopFailures(ok)
        #expect(okFailures.isEmpty, "\(okFailures)")
        while ok.enabled(all).contains(.nApply(0)) { ok.apply(.nApply(0), all, &cov) }
        while ok.enabled(all).contains(.aApply(0)) { ok.apply(.aApply(0), all, &cov) }
        let cleared = ok.phones[0].request == nil && ok.cardsOfR(0).isEmpty
        #expect(cleared, "the stop left a reminder or a card")
        let okAfter = stopFailures(ok)
        #expect(okAfter.isEmpty, "\(okAfter)")
        // The reducer skips the stop's removal: nothing ever removes the request.
        var noRemoval = w
        noRemoval.phones[0].nCalls.removeAll { !$0.isAdd }
        noRemoval.phones[0].trace.removalsOut = 0
        noRemoval.apply(.suspend(0), all, &cov)
        let intentOpen = noRemoval.phones[0].request != nil && noRemoval.phones[0].stopRemoveOpen
        #expect(intentOpen, "the broken reducer's stop intent is closed")
        let requestFails = stopFailures(noRemoval).contains { $0.detail.contains("request") }
        #expect(requestFails)
        // The reducer skips the card's end: no end decided, none issued.
        var noEnd = w
        let keep = noEnd.phones[0].aCalls.indices.filter { if case .end = noEnd.phones[0].aCalls[$0] { false } else { true } }
        noEnd.phones[0].aCallsAt = keep.map { noEnd.phones[0].aCallsAt[$0] }
        noEnd.phones[0].aCalls = keep.map { noEnd.phones[0].aCalls[$0] }
        for i in noEnd.phones[0].cards.indices {
            noEnd.phones[0].cards[i].endIssued = false
            noEnd.phones[0].cards[i].endCallIssued = false
        }
        noEnd.apply(.suspend(0), all, &cov)
        let cardFails = stopFailures(noEnd).contains { $0.detail.contains("card") }
        #expect(cardFails)
    }

    @Test("the plan's tables list exactly the model's rows")
    func tablesMatchPlan() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let plan = try String(contentsOf: root.appendingPathComponent("docs/research/chat-timer-plan.md"), encoding: .utf8)
        func rows(from start: String, to end: String) -> [String] {
            guard let a = plan.range(of: start), let b = plan.range(of: end, range: a.upperBound..<plan.endIndex) else { return [] }
            return plan[a.upperBound..<b.lowerBound].split(separator: "\n").compactMap { line in
                let cells = line.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
                guard cells.count > 2, let first = cells[1].first, first.isNumber else { return nil }
                return cells[1]
            }
        }
        let reminderRows = rows(from: "### 13.3 This phone's reminder", to: "### 13.4")
        let cardRows = rows(from: "### 13.4 This phone's Live Activity", to: "### 13.5")
        #expect(reminderRows == Rules.reminder.map(\.0), "§13.3 rows \(reminderRows)")
        #expect(Set(cardRows) == Set(Rules.card.map(\.0)), "§13.4 rows \(cardRows)")
    }
}
