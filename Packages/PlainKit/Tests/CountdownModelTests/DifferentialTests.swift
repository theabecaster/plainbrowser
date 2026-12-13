import Foundation
@testable import Messages
import Testing

/// Differential proof of the L2 countdown effects port (`CountdownEffects` in `Messages` vs. the
/// executable model in `Model/`). Runs the same seeded random walks as `ExplorerTests` (following
/// `ExplorerTests.Cap` via `PLAIN_COUNTDOWN_MODEL`: quick by default, smoke under `smoke`, full
/// under `full`, slow under `slow`) and compares model vs. product at every state for every phone:
/// - `desired` (request, add, rowGoes, ends with rules, needRecord, start)
/// - `effectWork` across all 5 `Scope`s and all 3 `Reach`es
/// - `owedAtOnce` and `stopStep` across all 3 `Reach`es
/// - `reconciled`, `recordIntent`, and `recordResult` at every event where the model invokes them
/// - 2 s tolerance invariance on whole-tick inputs (`CountdownChoices.dueWindowMs`)
/// - rule-name coverage against `Rules.swift` so the differential comparison is provably non-vacuous
@Suite struct DifferentialTests {
    private static let allScopes: [Scope] = [.pass, .first, .stop, .atOnce, .redraw]
    private static let allReaches: [Reach] = [.pending, .owned, .hide]

    /// `Rules.branches` tags fired by OS/APNs/runner events rather than returned by the pure
    /// `CountdownEffects` functions (`deliverStart`, `cardStart` verification read-back in the
    /// runner, `deliverContent`, `reboot`, dead-app `tick`).
    private static let nonCoreTableRules: Set<String> = [
        "13.4#1", "13.4#2", "13.4#6", "13.4#8", "13.4#10", "13.4#12", "13.4#13",
    ]

    struct Mismatch: Sendable, CustomStringConvertible {
        var walkLabel: String
        var rngSeed: UInt64
        var walkIndex: Int
        var stepIndex: Int
        var phone: Int
        var check: String
        var modelOutput: String
        var productOutput: String
        var trace: [Ev]

        var description: String {
            let hexSeed = String(rngSeed, radix: 16, uppercase: true)
            let traceText = trace.map(\.description).joined(separator: " | ")
            return """
            DIFFERENTIAL MISMATCH [\(walkLabel)] seed=0x\(hexSeed) walk=\(walkIndex) step=\(stepIndex) p\(phone) check=\(check)
              model:   \(modelOutput)
              product: \(productOutput)
              trace (\(trace.count)): \(traceText)
            """
        }
    }

    struct Stats: Sendable {
        var walksRun = 0
        var statesCompared = 0
        var phoneStatesCompared = 0
        var intentChecks = 0
        var resultChecks = 0
        var reconcileChecks = 0
        var toleranceChecks = 0
        var modelCov = Coverage()
        var productRulesHit = Set<String>()
    }

    // MARK: Primary Differential Gate (Same Seeded Walks as ExplorerTests)

    @Test("model and product core agree on every state of ExplorerTests's seeded random walks")
    func differentialRandomWalks() {
        var stats = Stats()
        var firstMismatch: Mismatch?

        // 1. Exact same 3 random-walk variants, seeds, prefixes, walk counts, length, and PRNG
        //    seeds as `ExplorerTests.randomWalks(_:)`.
        outer: for variant in 0..<3 {
            let lateStart = variant != 1
            var cfg = Config()
            cfg.lateStartGetsStoredEnd = lateStart
            cfg.senderPhone = variant == 2
            cfg.strayStart = true
            cfg.tapValues = [.inn, .late, .cant, .none]
            cfg.budget = ExplorerTests.walkBudget
            let suffix = variant == 2 ? " (with S's phone)" : lateStart ? "" : " (C14 f fails)"
            let walkCount = ExplorerTests.walks(4_000)

            for (seedName, seed, prefix) in Explorer.seeds(cfg) {
                let rngSeed = 0xC0FFEE &+ UInt64(seedName.count)
                let label = "random from \(seedName)\(suffix)"
                if let m = runDifferentialWalks(
                    label: label, cfg: cfg, from: seed, prefix: prefix,
                    walks: walkCount, length: 60, rngSeed: rngSeed,
                    checkTolerance: true, stats: &stats
                ) {
                    firstMismatch = m
                    break outer
                }
            }
        }

        // 2. Modified-sender (L7/L8) random walks, matching `ExplorerTests.modifiedClient(_:)`,
        //    proving the product never ends or rewrites a pushed card for a time mismatch.
        if firstMismatch == nil {
            modifiedOuter: for (name, baseCfg) in ExplorerTests.modifiedScenarios() {
                var walkCfg = baseCfg
                walkCfg.budget = ExplorerTests.walkBudget
                walkCfg.families = Set(Family.allCases).subtracting([.send, .sphone])
                walkCfg.senderEvents = baseCfg.senderEvents
                let walkCount = ExplorerTests.walks(1_000)
                for (seedName, seed, prefix) in Explorer.seeds(baseCfg) {
                    let rngSeed = 0x1781 &+ UInt64(seedName.count)
                    if let m = runDifferentialWalks(
                        label: "\(name) from \(seedName)", cfg: walkCfg, from: seed, prefix: prefix,
                        walks: walkCount, length: 60, rngSeed: rngSeed,
                        checkTolerance: true, stats: &stats
                    ) {
                        firstMismatch = m
                        break modifiedOuter
                    }
                }
            }
        }

        // 3. Tier A (`tierB = false`) local-card random walks (matching `ExplorerTests.scenarios()`
        //    `cards` alphabet without push-to-start) so local cards survive extensions and zero and
        //    execute through `applyACall(.redraw)` (`Reducer.swift:1031`), hitting `13.4#5` in
        //    `stats.modelCov.hits` on the same states where the product core produces `13.4#5`.
        if firstMismatch == nil {
            var tierACfg = Config()
            tierACfg.tierB = false
            tierACfg.families = [
                .tick, .sender, .deliver, .tap, .appStep, .fast, .fire,
                .swipe, .crash, .launch, .background, .reboot, .unlock, .wallJump, .hide,
            ]
            tierACfg.senderEvents = [.extend, .cancel]
            tierACfg.tapValues = [.inn, .cant]
            tierACfg.individualDelivery = false
            tierACfg.phoneOneFull = false
            tierACfg.budget = Budget(
                taps: 1, senderChanges: 1, crashes: 1, reboots: 1, wallJumps: 1, hides: 1, swipes: 1
            )
            let walkCount = ExplorerTests.walks(1_000)
            for (seedName, seed, prefix) in Explorer.seeds(tierACfg) where seedName == "p0 in" || seedName == "both in" {
                let rngSeed = 0x1345 &+ UInt64(seedName.count)
                if let m = runDifferentialWalks(
                    label: "tier A cards from \(seedName)", cfg: tierACfg, from: seed, prefix: prefix,
                    walks: walkCount, length: 60, rngSeed: rngSeed,
                    checkTolerance: true, stats: &stats
                ) {
                    firstMismatch = m
                    break
                }
            }

            // 4. Short deterministic differential prefixes driven by `Explorer.drive` so rarer
            //    `coreTableRules` (`13.4#5`, `13.3#7`, `13.4#8left`, `13.4#3`) stay reached at
            //    `quick` without weakening any check.
            if firstMismatch == nil {
                let (_, p0In, p0Prefix) = Explorer.seeds(tierACfg)[2]
                firstMismatch = runDifferentialPrefix(
                    label: "deterministic local re-time", cfg: tierACfg, from: p0In, prefix: p0Prefix,
                    goals: [.event(.extend), .event(.readStart(0)), .event(.queueRead(0))], settle: true,
                    checkTolerance: true, stats: &stats
                )
            }
            if firstMismatch == nil {
                var leaveCfg = tierACfg
                leaveCfg.families.insert(.member)
                leaveCfg.budget.membership = 1
                let (_, p0In, p0Prefix) = Explorer.seeds(leaveCfg)[2]
                firstMismatch = runDifferentialPrefix(
                    label: "deterministic conversation leave", cfg: leaveCfg, from: p0In, prefix: p0Prefix,
                    goals: [.event(.member(.leave, 0))], settle: true,
                    checkTolerance: true, stats: &stats
                )
            }
            if firstMismatch == nil {
                let tierBCfg: Config = {
                    var c = Config()
                    c.budget = ExplorerTests.walkBudget
                    return c
                }()
                let (_, p0In, p0Prefix) = Explorer.seeds(tierBCfg)[2]
                firstMismatch = runDifferentialPrefix(
                    label: "deterministic pushed card ends local card", cfg: tierBCfg, from: p0In, prefix: p0Prefix,
                    goals: [
                        .event(.deliverStart(0)),
                        Explorer.Goal("p0 ends local card under pushed card") { w, ev in
                            guard ev == .appStep(0),
                                  case .begin(.cardEnd, "13.4#3")? = w.queueWork(0, tierBCfg) else { return false }
                            return true
                        },
                    ],
                    settle: true, checkTolerance: true, stats: &stats
                )
            }
        }

        print(
            "differential (\(ExplorerTests.cap)): \(stats.walksRun) walks, \(stats.statesCompared) states "
                + "(\(stats.phoneStatesCompared) phone-states, \(stats.toleranceChecks) 2s-tolerance checks, "
                + "\(stats.reconcileChecks) reconciled, \(stats.intentChecks) recordIntent, \(stats.resultChecks) recordResult); "
                + "matched rules (\(stats.productRulesHit.count)): \(stats.productRulesHit.sorted().joined(separator: " "))"
        )

        #expect(firstMismatch == nil, "\(firstMismatch?.description ?? "")")
        #expect(stats.statesCompared > 0)

        // Coverage: every rule name in `Rules.swift` reached by the walk that belongs to the pure
        // core (or `recordResult` arming `#1`/`#7`) must have been produced by the product core on
        // the exact same state.
        let coreTableRules = Set(Rules.branches).subtracting(Self.nonCoreTableRules)
        let reachedCoreRules = coreTableRules.intersection(stats.modelCov.hits)
        let missing = reachedCoreRules.subtracting(stats.productRulesHit).sorted()
        #expect(missing.isEmpty, "Rules.swift core rules reached by model walk but never produced by product: \(missing)")
        #expect(
            reachedCoreRules.count == coreTableRules.count,
            "walk did not reach all core Rules.swift branches; missing from walk: \(coreTableRules.subtracting(reachedCoreRules).sorted())"
        )
    }

    /// Targeted boundary pin verifying that `CountdownChoices.dueWindowMs` (2 s) never changes a
    /// decision on whole-tick inputs at `toleranceTickMs` (10 s/tick > 2 s) across all 5 places
    /// that read `dueWindowMs` (`isDue`, fire-time diff, `recordMatches` offset, `staleWall` drift,
    /// and late-grace replace).
    @Test("2 s tolerance never alters any decision on coarse whole-tick boundary inputs")
    func twoSecondToleranceInvariantOnWholeTicks() {
        var cfg = Config()
        cfg.strayStart = true
        cfg.budget = ExplorerTests.walkBudget
        let (_, seed, _) = Explorer.seeds(cfg)[2] // "p0 in": armed reminder + live local card
        var w = seed
        var cov = Coverage()

        // Walk through 1-tick skew, +2-tick extension, +2-tick wall jump, due window, and late grace.
        var samples: [World] = [w]
        for ev in [Ev.tick, .sample(0, -1), .wallJump(0, 2), .hide(0), .unhide(0), .extend, .tick, .tick, .tick, .tick] {
            if w.enabled(cfg).contains(ev) {
                w.apply(ev, cfg, &cov)
                samples.append(w)
            }
        }
        var stats = Stats()
        for (idx, state) in samples.enumerated() {
            for p in state.phones.indices {
                let m = compareState(
                    state, phone: p, cfg: cfg, label: "boundary", rngSeed: 0,
                    walkIndex: 0, stepIndex: idx, trace: [], checkTolerance: true, stats: &stats
                )
                #expect(m == nil, "\(m?.description ?? "")")
            }
        }
        #expect(stats.toleranceChecks == samples.count * 2)
    }

    // MARK: Walk Driver

    private func runDifferentialWalks(
        label: String, cfg: Config, from seed: World, prefix: [Ev],
        walks: Int, length: Int, rngSeed: UInt64,
        checkTolerance: Bool, stats: inout Stats
    ) -> Mismatch? {
        var rng = SplitMix(state: rngSeed)
        for walkIdx in 0..<walks {
            stats.walksRun += 1
            var w = seed
            var trace = prefix

            // Step 0: compare the seed state itself.
            stats.statesCompared += 1
            for p in w.phones.indices {
                if let m = compareState(
                    w, phone: p, cfg: cfg, label: label, rngSeed: rngSeed,
                    walkIndex: walkIdx, stepIndex: 0, trace: trace,
                    checkTolerance: checkTolerance, stats: &stats
                ) {
                    return m
                }
            }

            for step in 1...length {
                let evs = w.enabled(cfg)
                guard !evs.isEmpty else { break }
                let ev = evs[rng.below(evs.count)]

                // Compare `recordIntent`, `recordResult`, and `reconciled` at the exact events
                // where the model calls them, before mutating `w`.
                if let m = compareEventWrites(
                    w, event: ev, cfg: cfg, label: label, rngSeed: rngSeed,
                    walkIndex: walkIdx, stepIndex: step, trace: trace, stats: &stats
                ) {
                    return m
                }

                w.apply(ev, cfg, &stats.modelCov)
                trace.append(ev)
                stats.statesCompared += 1

                for p in w.phones.indices {
                    if let m = compareState(
                        w, phone: p, cfg: cfg, label: label, rngSeed: rngSeed,
                        walkIndex: walkIdx, stepIndex: step, trace: trace,
                        checkTolerance: checkTolerance, stats: &stats
                    ) {
                        return m
                    }
                }
            }
        }
        return nil
    }

    private func runDifferentialPrefix(
        label: String, cfg: Config, from seed: World, prefix: [Ev],
        goals: [Explorer.Goal], settle: Bool, checkTolerance: Bool, stats: inout Stats
    ) -> Mismatch? {
        stats.walksRun += 1
        var w = seed
        var trace = prefix
        var step = 0
        var mismatch: Mismatch?

        // Step 0: compare the seed state itself.
        stats.statesCompared += 1
        for p in w.phones.indices {
            if let m = compareState(
                w, phone: p, cfg: cfg, label: label, rngSeed: 0,
                walkIndex: 0, stepIndex: 0, trace: trace,
                checkTolerance: checkTolerance, stats: &stats
            ) {
                return m
            }
        }

        var prefixCov = Coverage()
        let drove = Explorer.drive(&w, cfg, goals: goals, cov: &prefixCov, label: label) { hook in
            observePrefixHook(
                hook, cfg: cfg, label: label, checkTolerance: checkTolerance,
                step: &step, trace: &trace, mismatch: &mismatch, stats: &stats
            )
        }
        stats.modelCov.hits.formUnion(prefixCov.hits)
        if let mismatch { return mismatch }
        guard drove else { return nil }

        if settle {
            var settleCov = Coverage()
            Explorer.settlePhone(&w, cfg, phone: 0, cov: &settleCov, label: label) { hook in
                observePrefixHook(
                    hook, cfg: cfg, label: label, checkTolerance: checkTolerance,
                    step: &step, trace: &trace, mismatch: &mismatch, stats: &stats
                )
            }
            stats.modelCov.hits.formUnion(settleCov.hits)
        }
        return mismatch
    }

    private func observePrefixHook(
        _ hook: Explorer.DriveHook, cfg: Config, label: String, checkTolerance: Bool,
        step: inout Int, trace: inout [Ev], mismatch: inout Mismatch?, stats: inout Stats
    ) -> Bool {
        switch hook {
        case .before(let current, let ev):
            step += 1
            if let m = compareEventWrites(
                current, event: ev, cfg: cfg, label: label, rngSeed: 0,
                walkIndex: 0, stepIndex: step, trace: trace, stats: &stats
            ) {
                mismatch = m
                return false
            }
            return true
        case .after(let updated, let ev):
            trace.append(ev)
            stats.statesCompared += 1
            for p in updated.phones.indices {
                if let m = compareState(
                    updated, phone: p, cfg: cfg, label: label, rngSeed: 0,
                    walkIndex: 0, stepIndex: step, trace: trace,
                    checkTolerance: checkTolerance, stats: &stats
                ) {
                    mismatch = m
                    return false
                }
            }
            return true
        }
    }

    // MARK: Per-State Differential Comparison

    private func compareState(
        _ w: World, phone p: Int, cfg: Config, label: String,
        rngSeed: UInt64, walkIndex: Int, stepIndex: Int, trace: [Ev],
        checkTolerance: Bool, stats: inout Stats
    ) -> Mismatch? {
        stats.phoneStatesCompared += 1
        let ph = w.phones[p]
        let clockShift = w.now(p).map { $0 - w.server.now } ?? 0
        let cardOrder = ph.cards.isEmpty ? [] : ph.cards.map(\.id)
        let bundle = ProductMapping.mapPhone(w, phone: p, cfg, tickMs: ProductMapping.defaultTickMs, dueWindowMs: 0)
        let tolBundle: ProductMapping.ProductBundle?
        if checkTolerance {
            stats.toleranceChecks += 1
            tolBundle = ProductMapping.mapPhone(
                w, phone: p, cfg,
                tickMs: ProductMapping.toleranceTickMs,
                dueWindowMs: CountdownChoices.dueWindowMs
            )
        } else {
            tolBundle = nil
        }

        func fail(_ check: String, model: String, product: String) -> Mismatch {
            Mismatch(
                walkLabel: label, rngSeed: rngSeed, walkIndex: walkIndex, stepIndex: stepIndex,
                phone: p, check: check, modelOutput: model, productOutput: product, trace: trace
            )
        }

        // 1. `desired` (+ 2 s tolerance invariance)
        let mDes = ProductMapping.modelDesired(w, phone: p, cfg)
        let pDes = ProductMapping.productDesired(bundle, cardOrder: cardOrder)
        if let m = checkDesiredMatch(mDes, pDes, account: ph.account, cardsOfRCount: w.cardsOfR(p).count, fail: fail) {
            return m
        }
        if let tolBundle {
            let tDes = ProductMapping.productDesired(tolBundle, cardOrder: cardOrder)
            if tDes != pDes {
                return fail("2sTolerance.desired", model: "\(pDes)", product: "\(tDes)")
            }
        }
        for e in pDes.ends { stats.productRulesHit.insert(e.rule) }
        if let r = pDes.rowGoes { stats.productRulesHit.insert(r) }
        if case .none(let why, _) = pDes.request { stats.productRulesHit.insert(why.rule) }

        // 2. `owedAtOnce` across all 3 reaches (and `recordResult` when an at-once removal applies)
        for reach in Self.allReaches {
            let mAtOnce = w.owedAtOnce(p, cfg, reach: reach)
            let pAtOnce = ProductMapping.productOwedAtOnce(bundle, reach: reach)
            if mAtOnce != pAtOnce {
                return fail("owedAtOnce(\(reach))", model: String(describing: mAtOnce), product: String(describing: pAtOnce))
            }
            if let tolBundle {
                let tAtOnce = ProductMapping.productOwedAtOnce(tolBundle, reach: reach)
                if tAtOnce != pAtOnce {
                    return fail("2sTolerance.owedAtOnce(\(reach))", model: String(describing: pAtOnce), product: String(describing: tAtOnce))
                }
            }
            if let a = pAtOnce {
                stats.productRulesHit.insert(a.why.rule)
                let res: World.CallResult = .removed(a.why.readback, fired: w.firedEvidence(p), rang: ph.deliveredRow != nil)
                let mRem = ProductMapping.runModelRecordResult(w, phone: p, result: res, byOp: false, cfg)
                let pRem = ProductMapping.runProductRecordResult(bundle, result: res, byOp: false, clockShift: clockShift)
                stats.resultChecks += 1
                if mRem != pRem {
                    return fail("recordResult(atOnce \(reach))", model: "\(mRem)", product: "\(pRem)")
                }
            }
        }

        // 3. `stopStep` across all 3 reaches
        for reach in Self.allReaches {
            let mStop = ProductMapping.modelStopStep(w, phone: p, cfg, reach: reach)
            let pStop = ProductMapping.productStopStep(bundle, reach: reach, clockShift: clockShift)
            if mStop != pStop {
                return fail("stopStep(\(reach))", model: String(describing: mStop), product: String(describing: pStop))
            }
            if let tolBundle {
                let tStop = ProductMapping.productStopStep(tolBundle, reach: reach, clockShift: clockShift)
                if tStop != pStop {
                    return fail("2sTolerance.stopStep(\(reach))", model: String(describing: pStop), product: String(describing: tStop))
                }
            }
            if let rule = pStop?.ruleName { stats.productRulesHit.insert(rule) }
        }

        // 4. `effectWork` across all 5 scopes × all 3 reaches
        for scope in Self.allScopes {
            for reach in Self.allReaches {
                let mWork = ProductMapping.modelEffectWork(w, phone: p, cfg, scope: scope, reach: reach)
                let pWork = ProductMapping.productEffectWork(
                    bundle, scope: scope, reach: reach, cardOrder: cardOrder, clockShift: clockShift
                )
                if mWork != pWork {
                    return fail(
                        "effectWork(\(scope), \(reach))",
                        model: String(describing: mWork),
                        product: String(describing: pWork)
                    )
                }
                if let tolBundle {
                    let tWork = ProductMapping.productEffectWork(
                        tolBundle, scope: scope, reach: reach, cardOrder: cardOrder, clockShift: clockShift
                    )
                    if tWork != pWork {
                        return fail("2sTolerance.effectWork(\(scope), \(reach))", model: String(describing: pWork), product: String(describing: tWork))
                    }
                }
                if let rule = pWork?.ruleName { stats.productRulesHit.insert(rule) }
            }
        }

        // 5. `reconciled`
        let mRec = ProductMapping.modelReconciled(w, phone: p, cfg)
        let pRec = ProductMapping.productReconciled(bundle, clockShift: clockShift, sampled: w.now(p) != nil)
        stats.reconcileChecks += 1
        if mRec != pRec {
            return fail("reconciled", model: "\(mRec)", product: "\(pRec)")
        }
        if let tolBundle {
            let tRec = ProductMapping.productReconciled(tolBundle, clockShift: clockShift, sampled: w.now(p) != nil)
            if tRec != pRec {
                return fail("2sTolerance.reconciled", model: "\(pRec)", product: "\(tRec)")
            }
        }
        for rule in pRec.rulesHit { stats.productRulesHit.insert(rule) }

        // 6. Multi-account isolation check whenever `ph.account == .other`
        if ph.account == .other {
            let otherBundle = ProductMapping.mapPhoneAsOtherAccount(w, phone: p, cfg, tickMs: ProductMapping.defaultTickMs)
            let otherDes = ProductMapping.productDesired(otherBundle, cardOrder: cardOrder)
            if ph.request != nil && otherDes.request != .none(.notSignedIn, atOnce: false) {
                return fail("otherAccount.desired.request", model: "none(.notSignedIn)", product: "\(otherDes.request)")
            }
            if ph.deliveredRow != nil && otherDes.rowGoes != CountdownEffectsRule.signOutRowRemoved {
                return fail("otherAccount.desired.rowGoes", model: CountdownEffectsRule.signOutRowRemoved, product: String(describing: otherDes.rowGoes))
            }
            for c in ph.cards where !otherDes.ends.contains(where: { $0.id == c.id && $0.rule == CountdownEffectsRule.cardWrongAccountOrStop }) {
                return fail("otherAccount.desired.ends", model: "card \(c.id) ends via 13.4#8a", product: "\(otherDes.ends)")
            }
            let otherRec = CountdownEffects.reconciled(otherBundle.main, otherBundle.ctx)
            if otherRec.local.rem != .none {
                return fail("otherAccount.reconciled.rem", model: ".none (G12 isolated)", product: "\(otherRec.local.rem)")
            }
        }

        return nil
    }

    private func checkDesiredMatch(
        _ m: ProductMapping.ComparableDesired,
        _ p: ProductMapping.ComparableDesired,
        account: Acct,
        cardsOfRCount: Int,
        fail: (String, String, String) -> Mismatch
    ) -> Mismatch? {
        if m.request != p.request || m.add != p.add || m.rowGoes != p.rowGoes || m.ends != p.ends || m.start != p.start {
            return fail("desired", "\(m)", "\(p)")
        }
        if account == .r {
            if m.needRecord != p.needRecord {
                return fail("desired.needRecord", "\(m)", "\(p)")
            }
        } else {
            // While signed out (`account != .r`), the model never deletes `ph.stored` and `cardsOfR`
            // does not filter on `ph.account`, so a late R card produces dead `needRecord = true`
            // (preempted by `13.4#8a` in `cardStep`; `signedOutClean` forbids writing a record).
            // Product rightly keeps `needRecord == false` whenever signed out.
            if p.needRecord {
                return fail("desired.needRecord(signedOut)", "false", "true")
            }
            if m.needRecord && (cardsOfRCount == 0 || !m.ends.contains(where: { $0.rule == CountdownEffectsRule.cardWrongAccountOrStop })) {
                return fail("desired.needRecord(signedOutUnexpected)", "\(m)", "\(p)")
            }
        }
        return nil
    }

    // MARK: Event-Level `recordIntent` / `recordResult` / `reconciled` Checks

    private func compareEventWrites(
        _ w: World, event ev: Ev, cfg: Config, label: String,
        rngSeed: UInt64, walkIndex: Int, stepIndex: Int, trace: [Ev],
        stats: inout Stats
    ) -> Mismatch? {
        func fail(_ p: Int, _ check: String, model: String, product: String) -> Mismatch {
            Mismatch(
                walkLabel: label, rngSeed: rngSeed, walkIndex: walkIndex, stepIndex: stepIndex,
                phone: p, check: check, modelOutput: model, productOutput: product, trace: trace + [ev]
            )
        }

        switch ev {
        case .appStep(let p):
            let ph = w.phones[p]
            let clockShift = w.now(p).map { $0 - w.server.now } ?? 0
            let bundle = ProductMapping.mapPhone(w, phone: p, cfg)
            if let op = ph.op {
                guard op.phase == 2 else { return nil }
                return compareOpFinishWrites(
                    w, phone: p, op: op, bundle: bundle, clockShift: clockShift,
                    cfg: cfg, fail: fail, stats: &stats
                )
            }
            guard let work = w.queueWork(p, cfg) else { return nil }
            switch work {
            case .reconcile:
                let mRec = ProductMapping.modelReconciled(w, phone: p, cfg)
                let pRec = ProductMapping.productReconciled(bundle, clockShift: clockShift, sampled: w.now(p) != nil)
                stats.reconcileChecks += 1
                if mRec != pRec { return fail(p, "event.reconciled", model: "\(mRec)", product: "\(pRec)") }
                for r in pRec.rulesHit { stats.productRulesHit.insert(r) }
            case .signOutFinish:
                let res: World.CallResult = .removed(.fired, fired: w.firedEvidence(p), rang: false)
                let mRem = ProductMapping.runModelRecordResult(w, phone: p, result: res, byOp: false, cfg)
                let pRem = ProductMapping.runProductRecordResult(bundle, result: res, byOp: false, clockShift: clockShift)
                stats.resultChecks += 1
                if mRem != pRem { return fail(p, "event.signOutFinish.recordResult", model: "\(mRem)", product: "\(pRem)") }
            case .begin(let kind, _):
                switch kind {
                case .remAdd where !ph.stopMark && !ph.nseMark, .remRemove:
                    let mInt = ProductMapping.runModelRecordIntent(w, phone: p, kind: kind, cfg)
                    let pInt = ProductMapping.runProductRecordIntent(bundle, kind: kind, clockShift: clockShift)
                    stats.intentChecks += 1
                    if pInt != mInt { return fail(p, "event.appStep.recordIntent", model: "\(mInt)", product: String(describing: pInt)) }
                default:
                    break
                }
            default:
                break
            }

        case .fastStep(let p):
            let ph = w.phones[p]
            let clockShift = w.now(p).map { $0 - w.server.now } ?? 0
            let bundle = ProductMapping.mapPhone(w, phone: p, cfg)
            if let op = ph.fastOp {
                guard op.phase == 2 else { return nil }
                return compareOpFinishWrites(
                    w, phone: p, op: op, bundle: bundle, clockShift: clockShift,
                    cfg: cfg, fail: fail, stats: &stats
                )
            }
            if case .begin(let kind, _)? = w.effectWork(p, cfg, .stop), case .remRemove = kind {
                let mInt = ProductMapping.runModelRecordIntent(w, phone: p, kind: kind, cfg)
                let pInt = ProductMapping.runProductRecordIntent(bundle, kind: kind, clockShift: clockShift)
                stats.intentChecks += 1
                if pInt != mInt { return fail(p, "event.fastStep.recordIntent", model: "\(mInt)", product: String(describing: pInt)) }
            }

        case .tap(let p, .cant), .notifTap(let p, .cant):
            let ph = w.phones[p]
            let fromRow: Bool = if case .notifTap = ev { true } else { false }
            guard w.signedInR(p), !(cfg.cantWaitsForStarts && (!ph.waiting.isEmpty || w.startInFlight(p))) else { return nil }
            let clockShift = w.now(p).map { $0 - w.server.now } ?? 0
            let bundle = ProductMapping.mapPhone(w, phone: p, cfg)
            var stopped = w
            stopped.phones[p].stopMark = true
            let hasFirstRemoval: Bool = if case .now? = stopped.effectWork(p, cfg, .atOnce, reach: .owned) { true } else { false }
            let fired = hasFirstRemoval ? w.firedEvidence(p) : false
            let rang = fromRow || ph.deliveredRow != nil
            let res: World.CallResult = .removed(.fired, fired: fired, rang: rang)
            let mRem = ProductMapping.runModelRecordResult(w, phone: p, result: res, byOp: false, cfg)
            let pRem = ProductMapping.runProductRecordResult(bundle, result: res, byOp: false, clockShift: clockShift)
            stats.resultChecks += 1
            if mRem != pRem { return fail(p, "event.cant.recordResult", model: "\(mRem)", product: "\(pRem)") }

        case .takeTap(let p):
            guard let waiting = w.phones[p].waiting.first, waiting.value == .cant, w.signedInR(p) else { return nil }
            let ph = w.phones[p]
            let clockShift = w.now(p).map { $0 - w.server.now } ?? 0
            let bundle = ProductMapping.mapPhone(w, phone: p, cfg)
            var stopped = w
            stopped.phones[p].stopMark = true
            let hasFirstRemoval: Bool = if case .now? = stopped.effectWork(p, cfg, .atOnce, reach: .owned) { true } else { false }
            let fired = waiting.fired || (hasFirstRemoval && w.firedEvidence(p))
            let rang = waiting.fromRow || waiting.rang || ph.deliveredRow != nil
            let res: World.CallResult = .removed(.fired, fired: fired, rang: rang)
            let mRem = ProductMapping.runModelRecordResult(w, phone: p, result: res, byOp: false, cfg)
            let pRem = ProductMapping.runProductRecordResult(bundle, result: res, byOp: false, clockShift: clockShift)
            stats.resultChecks += 1
            if mRem != pRem { return fail(p, "event.takeTapCant.recordResult", model: "\(mRem)", product: "\(pRem)") }

        default:
            break
        }
        return nil
    }

    private func compareOpFinishWrites(
        _ w: World, phone p: Int, op: Op, bundle: ProductMapping.ProductBundle,
        clockShift: Int, cfg: Config,
        fail: (Int, String, String, String) -> Mismatch,
        stats: inout Stats
    ) -> Mismatch? {
        let ph = w.phones[p]
        switch op.kind {
        case .remAdd:
            let landed = w.pending(p)
            let res: World.CallResult = .added(pending: landed, failed: op.failed, fired: op.sawFire || w.firedEvidence(p))
            let mRem = ProductMapping.runModelRecordResult(w, phone: p, result: res, byOp: true, cfg)
            let pRem = ProductMapping.runProductRecordResult(bundle, result: res, byOp: true, clockShift: clockShift)
            stats.resultChecks += 1
            if mRem != pRem { return fail(p, "event.remAdd.recordResult", "\(mRem)", "\(pRem)") }
            if landed && pRem == .armed {
                stats.productRulesHit.insert(CountdownEffectsRule.armed)
                if ph.everArmed { stats.productRulesHit.insert(CountdownEffectsRule.rearmed) }
            }
        case .remRemove(let rb, _, _, let andThen):
            let res: World.CallResult = .removed(rb, fired: op.sawFire, rang: ph.deliveredRow != nil)
            let mRem = ProductMapping.runModelRecordResult(w, phone: p, result: res, byOp: true, cfg)
            let pRem = ProductMapping.runProductRecordResult(bundle, result: res, byOp: true, clockShift: clockShift)
            stats.resultChecks += 1
            if mRem != pRem { return fail(p, "event.remRemove.recordResult", "\(mRem)", "\(pRem)") }
            if let t = andThen, mRem == .none, !ph.stopMark, !ph.nseMark {
                var afterModel = w
                afterModel.recordResult(p, res, byOp: true, cfg)
                var afterBundle = bundle
                CountdownEffects.recordResult(&afterBundle.main.local, result: .removed(
                    rb == .consumed ? .consumed : rb == .rang ? .rang : .fired,
                    fired: op.sawFire, rang: ph.deliveredRow != nil
                ), byOp: true)
                let addKind: Op.Kind = .remAdd(fire: t.fire, redacted: t.redacted)
                let mInt = ProductMapping.runModelRecordIntent(afterModel, phone: p, kind: addKind, cfg)
                let pInt = ProductMapping.runProductRecordIntent(afterBundle, kind: addKind, clockShift: clockShift)
                stats.intentChecks += 1
                if pInt != mInt {
                    return fail(p, "event.remRemove.chainedRecordIntent", "\(mInt)", String(describing: pInt))
                }
            }
        default:
            break
        }
        return nil
    }
}
