import Foundation
@testable import Messages
import Testing

/// Differential proof of the countdown effects and order core (`CountdownEffects` +
/// `CountdownOrder` in `Messages` vs. the executable model in `Model/`). Runs the same seeded
/// random walks as `ExplorerTests` (following `ExplorerTests.Cap` via `PLAIN_COUNTDOWN_MODEL`:
/// quick by default, smoke under `smoke`, full under `full`, slow under `slow`) and compares
/// model vs. product at every state for every phone:
/// - `CountdownOrder`: `outcome`, `latestAction`, `effective` (answer + source), `lifted`,
///   `selection` (answer + source), `stopActive`, `drainDecision`, `promoteDecision`, and
///   `leaveCutDecision`
/// - `desired` (request, add, rowGoes, ends with rules, needRecord, start)
/// - `effectWork` across all 5 `Scope`s and all 3 `Reach`es
/// - `owedAtOnce` and `stopStep` across all 3 `Reach`es
/// - `reconciled`, `recordIntent`, `recordResult`, `.drain`, `.promote`, and `.leaveCut` at every
///   event where the model invokes them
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

    private struct ProductWaitingTap: Equatable, Sendable {
        var fired: Bool
        var rang: Bool
        var fromRow: Bool
    }

    private struct ProductPhoneTracker: Sendable {
        var waiting: [ProductWaitingTap] = []
        var queueOpActive = false
        var queueOpSawFire = false
        var fastOpActive = false
        var fastOpSawFire = false
    }

    private struct ProductPreEventSnapshot: Sendable {
        var pendingTap: ProductWaitingTap? = nil
        var waitingCountBefore = 0
        var hadPendingRequest = false
        var requestWasDue = false
        var hadOwnDeliveredRow = false
        var queueOpPhaseBefore: UInt8? = nil
        var queueOpIsRemRemoveBefore = false
        var fastOpPhaseBefore: UInt8? = nil
        var fastOpIsRemRemoveBefore = false
        var firedEvidenceBefore = false
    }

    /// Product-side shadow tracker for multi-step reminder calls (`waiting` taps across a local
    /// card start, `.remRemove` phase 0 -> phase 2, and `.remAdd` fire-while-in-flight). Derives
    /// every `fired`, `rang`, and `pending` input strictly from `ProductMapping.ProductBundle` and
    /// `CountdownEffects` (plus the tap event's `fromRow`), never from model `waiting.fired`,
    /// `waiting.rang`, or `op.sawFire` (L2 r1 F3 / r2 H1).
    private struct ProductWalkTracker: Sendable {
        var phones: [ProductPhoneTracker]
        var pre: [ProductPreEventSnapshot]

        init(phoneCount: Int) {
            self.phones = Array(repeating: ProductPhoneTracker(), count: phoneCount)
            self.pre = Array(repeating: ProductPreEventSnapshot(), count: phoneCount)
        }

        func peekWaiting(phone p: Int) -> ProductWaitingTap? {
            phones[p].waiting.first
        }

        func opSawFire(phone p: Int, isFast: Bool) -> Bool {
            isFast ? phones[p].fastOpSawFire : phones[p].queueOpSawFire
        }

        mutating func recordBefore(_ w: World, event ev: Ev, cfg: Config) {
            for i in pre.indices { pre[i] = ProductPreEventSnapshot() }
            for p in w.phones.indices where phones[p].queueOpActive || phones[p].fastOpActive {
                let bundle = ProductMapping.mapPhone(w, phone: p, cfg)
                pre[p].hadOwnDeliveredRow = CountdownEffects.hasOwnDeliveredRow(bundle.main, bundle.ctx)
                if let req = bundle.main.pendingRequest {
                    pre[p].hadPendingRequest = true
                    if let serverNow = bundle.ctx.serverNowMs,
                       let fv = CountdownEffects.fireViewServerMs(req, bundle.ctx) {
                        pre[p].requestWasDue = fv <= serverNow
                    }
                }
            }

            switch ev {
            case .tap(let p, let v), .notifTap(let p, let v):
                let fromRow: Bool = if case .notifTap = ev { true } else { false }
                let bundle = ProductMapping.mapPhone(w, phone: p, cfg)
                let pRang = (v == .cant) && CountdownEffects.hasOwnDeliveredRow(bundle.main, bundle.ctx)
                var stoppedInput = bundle.main
                stoppedInput.local.stopMark = true
                let pHasFirst: Bool = if v == .cant,
                    case .now? = CountdownEffects.effectWork(
                        stoppedInput, bundle.ctx, totalLiveCards: 0, bundle.cfg, scope: .atOnce, reach: .owned
                    ) { true } else { false }
                let pFired = pHasFirst && CountdownEffects.firedEvidence(bundle.main, bundle.ctx)
                pre[p].pendingTap = ProductWaitingTap(fired: pFired, rang: pRang, fromRow: fromRow)
                pre[p].waitingCountBefore = w.phones[p].waiting.count

            case .appStep(let p):
                if let op = w.phones[p].op {
                    pre[p].queueOpPhaseBefore = op.phase
                    if op.phase == 0, case .remRemove = op.kind {
                        let bundle = ProductMapping.mapPhone(w, phone: p, cfg)
                        pre[p].queueOpIsRemRemoveBefore = true
                        pre[p].firedEvidenceBefore = CountdownEffects.firedEvidence(bundle.main, bundle.ctx)
                    }
                }

            case .fastStep(let p):
                if let op = w.phones[p].fastOp {
                    pre[p].fastOpPhaseBefore = op.phase
                    if op.phase == 0, case .remRemove = op.kind {
                        let bundle = ProductMapping.mapPhone(w, phone: p, cfg)
                        pre[p].fastOpIsRemRemoveBefore = true
                        pre[p].firedEvidenceBefore = CountdownEffects.firedEvidence(bundle.main, bundle.ctx)
                    }
                }

            default:
                break
            }
        }

        mutating func recordAfter(_ w: World, event ev: Ev, cfg: Config) {
            switch ev {
            case .tap(let p, _), .notifTap(let p, _):
                if w.phones[p].waiting.count > pre[p].waitingCountBefore, let tap = pre[p].pendingTap {
                    phones[p].waiting.append(tap)
                }

            case .takeTap(let p):
                if !phones[p].waiting.isEmpty { phones[p].waiting.removeFirst() }

            case .crash(let p), .reboot(let p), .crashAfterFirstRemoval(let p), .readThenCrash(let p):
                phones[p].waiting.removeAll()
                phones[p].queueOpActive = false
                phones[p].queueOpSawFire = false
                phones[p].fastOpActive = false
                phones[p].fastOpSawFire = false

            case .appStep(let p):
                if pre[p].queueOpPhaseBefore == nil {
                    if w.phones[p].op != nil {
                        phones[p].queueOpActive = true
                        phones[p].queueOpSawFire = false
                    }
                } else if pre[p].queueOpPhaseBefore == 0 {
                    if pre[p].queueOpIsRemRemoveBefore && pre[p].firedEvidenceBefore {
                        phones[p].queueOpSawFire = true
                    }
                } else if pre[p].queueOpPhaseBefore == 2 {
                    phones[p].queueOpActive = w.phones[p].op != nil
                    phones[p].queueOpSawFire = false
                }

            case .fastStep(let p):
                if pre[p].fastOpPhaseBefore == nil {
                    if w.phones[p].fastOp != nil {
                        phones[p].fastOpActive = true
                        phones[p].fastOpSawFire = false
                    }
                } else if pre[p].fastOpPhaseBefore == 0 {
                    if pre[p].fastOpIsRemRemoveBefore && pre[p].firedEvidenceBefore {
                        phones[p].fastOpSawFire = true
                    }
                } else if pre[p].fastOpPhaseBefore == 2 {
                    phones[p].fastOpActive = w.phones[p].fastOp != nil
                    phones[p].fastOpSawFire = false
                }

            default:
                break
            }

            // Detect a due pending request firing while an op is in flight strictly from product state.
            for p in w.phones.indices where (phones[p].queueOpActive || phones[p].fastOpActive) && pre[p].hadPendingRequest {
                let bundleAfter = ProductMapping.mapPhone(w, phone: p, cfg)
                if bundleAfter.main.pendingRequest == nil {
                    let deliveredAppeared = !pre[p].hadOwnDeliveredRow
                        && CountdownEffects.hasOwnDeliveredRow(bundleAfter.main, bundleAfter.ctx)
                    if pre[p].requestWasDue || deliveredAppeared {
                        if phones[p].queueOpActive { phones[p].queueOpSawFire = true }
                        if phones[p].fastOpActive { phones[p].fastOpSawFire = true }
                    }
                }
            }
        }
    }

    struct Stats: Sendable {
        var walksRun = 0
        var statesCompared = 0
        var phoneStatesCompared = 0
        var orderChecks = 0
        var drainDecisionChecks = 0
        var promoteDecisionChecks = 0
        var leaveCutDecisionChecks = 0
        var drainEventChecks = 0
        var promoteEventChecks = 0
        var leaveCutEventChecks = 0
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
                let leaveGoalCfg = leaveCfg
                let (_, p0In, p0Prefix) = Explorer.seeds(leaveCfg)[2]
                firstMismatch = runDifferentialPrefix(
                    label: "deterministic conversation leave", cfg: leaveCfg, from: p0In, prefix: p0Prefix,
                    goals: [.event(.member(.leave, 0))], settle: true,
                    checkTolerance: true, stats: &stats
                )
                // Round 7 moved `leavesCut += 1` synchronously into `World.store` (`Reducer.swift:881`,
                // `G11.leaveCutAtStore`), so `f.leaves > ph.leavesCut` is never produced by `World.enabled`
                // alone. Build the stored-leave state via `Explorer.drive`, then rewind `leavesCut` to 0
                // (modeling crash recovery between storing `leaves_seen` and journaling `.cut`,
                // `build/l3b-design-plan.md §4.3`) so `.leaveCut` (`Reducer.swift:156, 1458-1464`) and
                // `CountdownOrder.leaveCutDecision` execute differentially end-to-end.
                if firstMismatch == nil {
                    var wLeave = p0In
                    var leaveCov = Coverage()
                    let leftDrove = Explorer.drive(
                        &wLeave, leaveGoalCfg, goals: [.event(.member(.leave, 0))], cov: &leaveCov,
                        label: "prepare stored leave for leaveCut"
                    ) { _ in true }
                    #expect(leftDrove)
                    if leftDrove {
                        Explorer.settlePhone(&wLeave, leaveGoalCfg, phone: 0, cov: &leaveCov, label: "settle stored leave") { _ in true }
                        wLeave.phones[0].leavesCut = 0
                        firstMismatch = runDifferentialPrefix(
                            label: "deterministic leaveCut recovery", cfg: leaveGoalCfg,
                            from: wLeave, prefix: p0Prefix + [.member(.leave, 0)],
                            goals: [
                                Explorer.Goal("p0 runs leaveCut for uncut stored leave") { w, ev in
                                    ev == .appStep(0) && w.queueWork(0, leaveGoalCfg) == .leaveCut
                                },
                            ],
                            settle: true, checkTolerance: true, stats: &stats
                        )
                    }
                }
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
            if firstMismatch == nil {
                // Deterministic unread-tap drain + promote prefixes (both valid and void/invalid
                // with stop-clear) so `.promote` and `.drain` execute even at `quick`.
                for isVoid in [false, true] {
                    guard firstMismatch == nil else { break }
                    var unreadCfg = Config()
                    unreadCfg.tierB = false
                    unreadCfg.voidCountdown = isVoid
                    unreadCfg.families = [.tick, .deliver, .tap, .appStep, .fast, .dispatch, .crash, .launch]
                    unreadCfg.tapValues = [.inn, .cant]
                    unreadCfg.individualDelivery = false
                    unreadCfg.phoneOneFull = false
                    unreadCfg.budget = Budget(taps: 2, crashes: 1)
                    let goalCfg = unreadCfg
                    let (_, startSeed, startPrefix) = Explorer.seeds(unreadCfg)[0]
                    firstMismatch = runDifferentialPrefix(
                        label: isVoid ? "deterministic void unread promote" : "deterministic valid unread promote",
                        cfg: unreadCfg, from: startSeed, prefix: startPrefix,
                        goals: [
                            .event(.tap(0, .cant)),
                            .event(.readStart(0)),
                            .event(.readTimeout(0)),
                            Explorer.Goal("p0 drains unread Can't") { w, ev in
                                ev == .appStep(0) && w.queueWork(0, goalCfg) == .drain
                            },
                            .event(.readStart(0)),
                            .event(.queueRead(0)),
                            Explorer.Goal("p0 promotes unread Can't") { w, ev in
                                ev == .appStep(0) && w.queueWork(0, goalCfg) == .promote
                            },
                        ],
                        settle: true, checkTolerance: true, stats: &stats
                    )
                }
            }
        }

        print(
            "differential (\(ExplorerTests.cap)): \(stats.walksRun) walks, \(stats.statesCompared) states "
                + "(\(stats.phoneStatesCompared) phone-states, \(stats.orderChecks) order, "
                + "\(stats.drainEventChecks) drain/\(stats.promoteEventChecks) promote/\(stats.leaveCutEventChecks) leaveCut events, "
                + "\(stats.toleranceChecks) 2s-tolerance checks, "
                + "\(stats.reconcileChecks) reconciled, \(stats.intentChecks) recordIntent, \(stats.resultChecks) recordResult); "
                + "matched rules (\(stats.productRulesHit.count)): \(stats.productRulesHit.sorted().joined(separator: " "))"
        )

        #expect(firstMismatch == nil, "\(firstMismatch?.description ?? "")")
        #expect(stats.statesCompared > 0)
        #expect(stats.orderChecks > 0)
        #expect(stats.drainEventChecks > 0)
        #expect(stats.promoteEventChecks > 0)
        #expect(stats.leaveCutEventChecks > 0)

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

    /// L2 r1 F2: `mapPhoneAsOtherAccount` keeps R's foreign App Group record, open sign-out,
    /// pending request, delivered row, and live cards alongside `"other"`'s own real held fold and
    /// local state on the SAME key `mainKey`, so any leak or same-key collision fails immediately.
    ///
    /// Reachability rule (`Model/Reducer.swift:418-419, 697-712, 1421-1428`; `Model/Effects.swift:247`):
    /// in the executable model, `.signOut` is only enabled while `account == .r && !signOutOpen` and
    /// `.signOutFinish` atomically clears `record = nil`, `account = .none`, and `signOutOpen = false`
    /// before `.signIn(_, .other)` is enabled, so `account == .other && signOutOpen == true` is
    /// unreachable. Build the full five-artifact state via a reachable `Explorer.drive` prefix instead
    /// of hand-mutating unreachable fields, then run both the full differential check on the reachable
    /// model state and `checkOtherAccountIsolation` under `"other"` on the same key.
    @Test("L2 r1 F2: other-account isolation preserves foreign record, open sign-out, and second-account state")
    func otherAccountMappingKeepsForeignArtifactsAndRealSecondAccountState() throws {
        var cfg = Config()
        cfg.strayStart = true
        cfg.budget = ExplorerTests.walkBudget
        let (_, seed, seedPrefix) = Explorer.seeds(cfg)[2] // "p0 in": armed reminder + live local card + App Group record

        // Reachable walk prefix producing all five foreign R artifacts on p0 simultaneously:
        // 1. Sample skew -1 at t=1 and tick to t=2 so p0 starts a replace (`.remRemove` -> `.remAdd`).
        // 2. Open `.signOut(0)` right before the chained `.remAdd` submits its `.add`, then `.crash(0)`
        //    so the orphaned `[.remove, .add]` remain queued in `nCalls` (`removalsOut == 1`).
        // 3. Tick to t=3 and `.fire(0)` the old request under R1(1) (`deliveredRow == .full`), then
        //    apply both orphaned `nCalls` (`.remove` then `.add`) so p0 holds a pending request, a
        //    delivered row, an open sign-out, R's App Group record, and R's live local card at once.
        let goals: [Explorer.Goal] = [
            .event(.tick),
            .event(.sample(0, -1)),
            .event(.tick),
            .event(.appStep(0)),
            .event(.appStep(0)),
            .event(.appStep(0)),
            .event(.signOut(0)),
            .event(.appStep(0)),
            .event(.crash(0)),
            .event(.tick),
            .event(.fire(0)),
            .event(.nApply(0)),
            .event(.nApply(0)),
        ]

        var w = seed
        var trace = seedPrefix
        var step = 0
        var cov = Coverage()
        var stats = Stats()
        var tracker = ProductWalkTracker(phoneCount: w.phones.count)
        var mismatch: Mismatch?
        var report = Report(name: "F2-other-account")

        let drove = Explorer.drive(&w, cfg, goals: goals, cov: &cov, label: "F2-other-account") { hook in
            let ok = observePrefixHook(
                hook, cfg: cfg, label: "F2-other-account", checkTolerance: true,
                step: &step, trace: &trace, tracker: &tracker, mismatch: &mismatch, stats: &stats
            )
            if ok, case .after(let updated, _) = hook {
                Explorer.check(updated, cfg, trace, eventual: false, into: &report)
            }
            return ok
        }
        #expect(drove)
        #expect(mismatch == nil, "\(mismatch?.description ?? "")")
        Explorer.check(w, cfg, trace, eventual: true, into: &report)
        #expect(report.failures.isEmpty, "\(report)")

        // Confirm the reachable state holds all five R artifacts simultaneously.
        let ph = w.phones[0]
        #expect(ph.account == .r)
        #expect(ph.signOutOpen == true)
        #expect(ph.record != nil)
        #expect(ph.request != nil && w.pending(0))
        #expect(ph.deliveredRow == .full)
        #expect(!ph.cards.isEmpty)

        let otherBundle = ProductMapping.mapPhoneAsOtherAccount(w, phone: 0, cfg)
        #expect(otherBundle.ctx.signedInAccountTag == ProductMapping.accountTagOther)
        #expect(otherBundle.ctx.signOutOpenForAccountTag == ProductMapping.accountTagR)
        #expect(otherBundle.main.record?.accountTag == ProductMapping.accountTagR)
        #expect(otherBundle.main.pendingRequest?.accountTag == ProductMapping.accountTagR)
        #expect(otherBundle.main.deliveredRow?.accountTag == ProductMapping.accountTagR)
        #expect(!otherBundle.main.liveCards.isEmpty)
        #expect(otherBundle.main.fold?.key == ProductMapping.mainKey)
        #expect(otherBundle.main.fold?.label == "OtherL")
        #expect(otherBundle.main.fold?.held == true)

        // With `"other"` signed in while R's sign-out is open, `effectWork(.pass, .pending)` must
        // skip R's open-sign-out branch and remove the foreign delivered row first via `reminderStep`.
        let cardOrder = ph.cards.map(\.id)
        let clockShift = w.now(0).map { $0 - w.server.now } ?? 0
        let otherPassWork = ProductMapping.productEffectWork(
            otherBundle, scope: .pass, reach: .pending, cardOrder: cardOrder, clockShift: clockShift
        )
        #expect(otherPassWork == .rowRemove(rule: CountdownEffectsRule.signOutRowRemoved))

        // Full model-vs-product comparison on the reachable state, plus explicit multi-account
        // isolation checks under `"other"` on the same key (both with and without foreign signOutOpen).
        let stateMismatch = compareState(
            w, phone: 0, cfg: cfg, label: "F2-other-account", rngSeed: 0,
            walkIndex: 0, stepIndex: step, trace: trace, checkTolerance: true, stats: &stats
        )
        #expect(stateMismatch == nil, "\(stateMismatch?.description ?? "")")

        func checkIsolation(_ state: World, label: String, stepIndex: Int, trace: [Ev]) {
            let cards = state.phones[0].cards.map(\.id)
            func makeFail(_ check: String, _ model: String, _ product: String) -> Mismatch {
                Mismatch(
                    walkLabel: label, rngSeed: 0, walkIndex: 0, stepIndex: stepIndex,
                    phone: 0, check: check, modelOutput: model, productOutput: product, trace: trace
                )
            }
            for foreignSignOutOpen in [false, true] {
                let m = checkOtherAccountIsolation(
                    state, phone: 0, cfg: cfg, cardOrder: cards,
                    foreignSignOutOpen: foreignSignOutOpen, fail: makeFail
                )
                #expect(m == nil, "\(m?.description ?? "")")
            }
        }
        checkIsolation(w, label: "F2-other-account", stepIndex: step, trace: trace)

        // Also drive reachable no-card variants (background -> `deleteRecord`, foreground -> `writeRecord`
        // overwriting R's foreign record on the same key) so `checkOtherAccountIsolation`'s
        // `otherMainD.ends.isEmpty` foreign-record `cardStep` branch is exercised too.
        let cardID = try #require(ph.cards.first?.id)
        var wNoCards = w
        var noCardsTrace = trace
        var noCardsCov = cov
        var noCardsStep = step
        var noCardsTracker = tracker
        let swiped = Explorer.drive(&wNoCards, cfg, goals: [.event(.swipe(0, cardID))], cov: &noCardsCov, label: "F2-other-account-swipe") { hook in
            observePrefixHook(
                hook, cfg: cfg, label: "F2-other-account-swipe", checkTolerance: true,
                step: &noCardsStep, trace: &noCardsTrace, tracker: &noCardsTracker, mismatch: &mismatch, stats: &stats
            )
        }
        #expect(swiped)
        #expect(mismatch == nil, "\(mismatch?.description ?? "")")
        Explorer.check(wNoCards, cfg, noCardsTrace, eventual: true, into: &report)
        #expect(report.failures.isEmpty, "\(report)")
        checkIsolation(wNoCards, label: "F2-other-account-no-cards-bg", stepIndex: noCardsStep, trace: noCardsTrace)

        var wNoCardsFg = wNoCards
        var fgTrace = noCardsTrace
        var fgCov = noCardsCov
        var fgStep = noCardsStep
        var fgTracker = noCardsTracker
        let launched = Explorer.drive(&wNoCardsFg, cfg, goals: [.event(.launch(0))], cov: &fgCov, label: "F2-other-account-launch") { hook in
            observePrefixHook(
                hook, cfg: cfg, label: "F2-other-account-launch", checkTolerance: true,
                step: &fgStep, trace: &fgTrace, tracker: &fgTracker, mismatch: &mismatch, stats: &stats
            )
        }
        #expect(launched)
        #expect(mismatch == nil, "\(mismatch?.description ?? "")")
        Explorer.check(wNoCardsFg, cfg, fgTrace, eventual: true, into: &report)
        #expect(report.failures.isEmpty, "\(report)")
        checkIsolation(wNoCardsFg, label: "F2-other-account-no-cards-fg", stepIndex: fgStep, trace: fgTrace)
    }

    /// L2 r1 F3: product `recordResult` checks derive `pending`, `fired`, and `rang` strictly from
    /// product state (`CountdownEffects.isPending`, `firedEvidence`, `hasOwnDeliveredRow`), never
    /// from the model's computed `World.CallResult`.
    @Test("L2 r1 F3: product call results derive pending, fired, and rang independently from product state")
    func productCallResultsDeriveIndependentlyFromProductState() {
        var cfg = Config()
        cfg.budget = ExplorerTests.walkBudget
        let (_, seed, _) = Explorer.seeds(cfg)[2] // "p0 in"
        var w = seed
        w.phones[0].deliveredRow = .full
        let clockShift = w.now(0).map { $0 - w.server.now } ?? 0
        var bundle = ProductMapping.mapPhone(w, phone: 0, cfg)

        // With R's own pending request & delivered row, product independently derives pending=true,
        // fired=true, rang=true -> `.added` arms and `.removed(.rang)` consumes.
        #expect(CountdownEffects.isPending(bundle.main) == true)
        #expect(CountdownEffects.firedEvidence(bundle.main, bundle.ctx) == true)
        #expect(CountdownEffects.hasOwnDeliveredRow(bundle.main, bundle.ctx) == true)
        let ownAdded = ProductMapping.runProductRecordResult(
            bundle,
            result: .added(
                pending: CountdownEffects.isPending(bundle.main),
                failed: false,
                fired: CountdownEffects.firedEvidence(bundle.main, bundle.ctx)
            ),
            byOp: true,
            clockShift: clockShift
        )
        #expect(ownAdded == .armed)

        // Mutating product state alone (foreign delivered row + removal in flight + future fire)
        // changes the independently derived product call result to pending=false, fired=false, rang=false.
        bundle.main.inFlightNotifications.hasRemovalInFlight = true
        bundle.main.deliveredRow?.accountTag = ProductMapping.accountTagOther
        bundle.main.local.remFireServerMs = (bundle.ctx.serverNowMs ?? ProductMapping.epochMs) + 60_000
        bundle.main.local.rem = .armed
        #expect(CountdownEffects.isPending(bundle.main) == false)
        #expect(CountdownEffects.firedEvidence(bundle.main, bundle.ctx) == false)
        #expect(CountdownEffects.hasOwnDeliveredRow(bundle.main, bundle.ctx) == false)
        let foreignRemoved = ProductMapping.runProductRecordResult(
            bundle,
            result: .removed(
                .rang,
                fired: CountdownEffects.firedEvidence(bundle.main, bundle.ctx),
                rang: CountdownEffects.hasOwnDeliveredRow(bundle.main, bundle.ctx)
            ),
            byOp: false,
            clockShift: clockShift
        )
        #expect(foreignRemoved == .none)

        // L2 r2 H1: deterministic reachable trace exercising `.remAdd` fire-while-in-flight where
        // Hide clears the delivered row before phase 2 (`w.firedEvidence == false`, `op.sawFire == true`),
        // proving `ProductWalkTracker` derives `fired` strictly from product state and matches `.consumed`.
        //
        // Step & queue count: storing `.extend` inside `.queueRead(0)` immediately runs the
        // post-event lock-free `.atOnce` pass (`Reducer.swift:747-749`), which queues `.remove(at: 2)`
        // for the obsolete `.early` request and sets `rem = .none` without consuming an `.appStep(0)`.
        // Therefore only 3 `.appStep(0)` steps precede `.tick` (a 4th while `op.phase == 1` would
        // force `Explorer.drive` to drain `nCalls` and finish `remAdd` early as helper steps).
        // `.hide(0)` then clears `deliveredRow` and appends `.remove(at: 3)` behind the unredacted
        // `.add`, giving exactly 3 queued `nCalls` (`[.remove(at: 2), .add, .remove(at: 3)]`) for
        // the 3 `.nApply(0)` goals before the final `remAdd` phase-2 `.appStep(0)`.
        let (_, p0In, p0Prefix) = Explorer.seeds(cfg)[2]
        var wAdd = p0In
        var traceAdd = p0Prefix
        var stepAdd = 0
        var covAdd = Coverage()
        var statsAdd = Stats()
        var trackerAdd = ProductWalkTracker(phoneCount: wAdd.phones.count)
        var mismatchAdd: Mismatch?
        let droveFireDuringAdd = Explorer.drive(
            &wAdd, cfg,
            goals: [
                .event(.tick),         // t: 0 -> 1; nCalls=[]
                .event(.tick),         // t: 1 -> 2; nCalls=[]
                .event(.extend),       // server end 3 -> 5; nCalls=[]
                .event(.readStart(0)), // nCalls=[]
                .event(.queueRead(0)), // stores .extend; post-event .atOnce(.early) -> nCalls=[.remove(at: 2)], rem=.none
                .event(.appStep(0)),   // reconcile verificationEnd (3 -> 5); nCalls=[.remove(at: 2)]
                .event(.appStep(0)),   // begin(.remAdd) for end=5 (phase 0); nCalls=[.remove(at: 2)]
                .event(.appStep(0)),   // remAdd phase 0 -> phase 1; nCalls=[.remove(at: 2), .add(at: 2)]
                .event(.tick),         // t: 2 -> 3 (op phase 1, nCalls all at t=2); nCalls=[.remove(at: 2), .add(at: 2)]
                .event(.fire(0)),      // old req fires at t=3: op.sawFire=true, deliveredRow=.full; nCalls=[.remove(at: 2), .add(at: 2)]
                .event(.hide(0)),      // (helper .fire(1) runs first) clears deliveredRow -> nCalls=[.remove(at: 2), .add(at: 2), .remove(at: 3)]
                .event(.nApply(0)),    // applies .remove(at: 2) -> nCalls=[.add(at: 2), .remove(at: 3)]
                .event(.nApply(0)),    // applies .add(at: 2) (request fire=6, op.phase=2) -> nCalls=[.remove(at: 3)]
                .event(.nApply(0)),    // applies .remove(at: 3) (request=nil) -> nCalls=[]
                Explorer.Goal("p0 finishes remAdd phase 2 after mid-add fire and hide") { w, ev in
                    guard ev == .appStep(0),
                          let op = w.phones[0].op,
                          op.phase == 2,
                          case .remAdd = op.kind,
                          op.sawFire,
                          w.phones[0].deliveredRow == nil,
                          !w.firedEvidence(0)
                    else { return false }
                    return true
                },
            ],
            cov: &covAdd,
            label: "H1-fire-during-remAdd-with-hide"
        ) { hook in
            observePrefixHook(
                hook, cfg: cfg, label: "H1-fire-during-remAdd-with-hide", checkTolerance: true,
                step: &stepAdd, trace: &traceAdd, tracker: &trackerAdd, mismatch: &mismatchAdd, stats: &statsAdd
            )
        }
        #expect(droveFireDuringAdd)
        #expect(mismatchAdd == nil, "\(mismatchAdd?.description ?? "")")
        #expect(wAdd.phones[0].rem == .consumed)
        #expect(statsAdd.resultChecks > 0)

        // L2 r2 H1: deterministic reachable trace exercising `.takeTap(0)` for a Can't queued behind
        // an in-flight local card start, proving product waiting-tap derivation matches the model.
        var localCfg = Config()
        localCfg.tierB = false
        localCfg.budget = ExplorerTests.walkBudget
        let (_, heldSeed, heldPrefix) = Explorer.seeds(localCfg)[1]
        var wTake = heldSeed
        var traceTake = heldPrefix
        var stepTake = 0
        var covTake = Coverage()
        var statsTake = Stats()
        var trackerTake = ProductWalkTracker(phoneCount: wTake.phones.count)
        var mismatchTake: Mismatch?
        let droveTakeTap = Explorer.drive(
            &wTake, localCfg,
            goals: [
                .event(.tap(0, .inn)),
                Explorer.Goal("p0 taps cant while card start in flight") { w, ev in
                    w.startInFlight(0) && ev == .tap(0, .cant)
                },
                .event(.takeTap(0)),
            ],
            cov: &covTake,
            label: "H1-waiting-cant-takeTap"
        ) { hook in
            observePrefixHook(
                hook, cfg: localCfg, label: "H1-waiting-cant-takeTap", checkTolerance: true,
                step: &stepTake, trace: &traceTake, tracker: &trackerTake, mismatch: &mismatchTake, stats: &statsTake
            )
        }
        #expect(droveTakeTap)
        #expect(mismatchTake == nil, "\(mismatchTake?.description ?? "")")
        #expect(statsTake.resultChecks > 0)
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
            var tracker = ProductWalkTracker(phoneCount: w.phones.count)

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
                    walkIndex: walkIdx, stepIndex: step, trace: trace,
                    tracker: tracker, stats: &stats
                ) {
                    return m
                }

                tracker.recordBefore(w, event: ev, cfg: cfg)
                w.apply(ev, cfg, &stats.modelCov)
                tracker.recordAfter(w, event: ev, cfg: cfg)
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
        var tracker = ProductWalkTracker(phoneCount: w.phones.count)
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
                step: &step, trace: &trace, tracker: &tracker, mismatch: &mismatch, stats: &stats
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
                    step: &step, trace: &trace, tracker: &tracker, mismatch: &mismatch, stats: &stats
                )
            }
            stats.modelCov.hits.formUnion(settleCov.hits)
        }
        return mismatch
    }

    private func observePrefixHook(
        _ hook: Explorer.DriveHook, cfg: Config, label: String, checkTolerance: Bool,
        step: inout Int, trace: inout [Ev], tracker: inout ProductWalkTracker,
        mismatch: inout Mismatch?, stats: inout Stats
    ) -> Bool {
        switch hook {
        case .before(let current, let ev):
            step += 1
            if let m = compareEventWrites(
                current, event: ev, cfg: cfg, label: label, rngSeed: 0,
                walkIndex: 0, stepIndex: step, trace: trace,
                tracker: tracker, stats: &stats
            ) {
                mismatch = m
                return false
            }
            tracker.recordBefore(current, event: ev, cfg: cfg)
            return true
        case .after(let updated, let ev):
            tracker.recordAfter(updated, event: ev, cfg: cfg)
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

        // 0. `CountdownOrder` derivations (`outcome`, `latestAction`, `effective`, `lifted`,
        //    `selection`, `stopActive`) and `.drain`/`.promote`/`.leaveCut` decisions on every state.
        let mOrder = ProductMapping.modelOrderSnapshot(w, phone: p, cfg)
        let pOrder = ProductMapping.productOrderSnapshot(bundle)
        stats.orderChecks += 1
        if mOrder != pOrder {
            return fail("order", model: "\(mOrder)", product: "\(pOrder)")
        }
        if let tolBundle {
            let tOrder = ProductMapping.productOrderSnapshot(tolBundle)
            if tOrder != pOrder {
                return fail("2sTolerance.order", model: "\(pOrder)", product: "\(tOrder)")
            }
        }

        let mDrain = ProductMapping.modelDrainDecision(w, phone: p, cfg)
        let pDrain = ProductMapping.productDrainDecision(bundle)
        stats.drainDecisionChecks += 1
        if mDrain != pDrain {
            return fail("drainDecision", model: "\(mDrain)", product: "\(pDrain)")
        }
        if let tolBundle {
            let tDrain = ProductMapping.productDrainDecision(tolBundle)
            if tDrain != pDrain {
                return fail("2sTolerance.drainDecision", model: "\(pDrain)", product: "\(tDrain)")
            }
        }

        let mPromote = ProductMapping.modelPromoteDecision(w, phone: p, cfg)
        let pPromote = ProductMapping.productPromoteDecision(bundle)
        stats.promoteDecisionChecks += 1
        if mPromote != pPromote {
            return fail("promoteDecision", model: String(describing: mPromote), product: String(describing: pPromote))
        }
        if let tolBundle {
            let tPromote = ProductMapping.productPromoteDecision(tolBundle)
            if tPromote != pPromote {
                return fail("2sTolerance.promoteDecision", model: String(describing: pPromote), product: String(describing: tPromote))
            }
        }

        let mLeaveCut = ProductMapping.modelLeaveCutDecision(w, phone: p, cfg)
        let pLeaveCut = ProductMapping.productLeaveCutDecision(bundle)
        stats.leaveCutDecisionChecks += 1
        if mLeaveCut != pLeaveCut {
            return fail("leaveCutDecision", model: String(describing: mLeaveCut), product: String(describing: pLeaveCut))
        }
        if let tolBundle {
            let tLeaveCut = ProductMapping.productLeaveCutDecision(tolBundle)
            if tLeaveCut != pLeaveCut {
                return fail("2sTolerance.leaveCutDecision", model: String(describing: pLeaveCut), product: String(describing: tLeaveCut))
            }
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
            if let mAtOnce,
               let pRawAtOnce = CountdownEffects.owedAtOnce(
                   bundle.main, bundle.ctx, bundle.cfg, reach: ProductMapping.mapReach(reach)
               ) {
                stats.productRulesHit.insert(pRawAtOnce.why.rule)
                // L2 r1 F3 / r2 H1: derive fired/rang independently on each side from its own state.
                let mFired = w.firedEvidence(p)
                let mRang = ph.deliveredRow != nil
                let mRes: World.CallResult = .removed(mAtOnce.why.readback, fired: mFired, rang: mRang)
                let pFired = CountdownEffects.firedEvidence(bundle.main, bundle.ctx)
                let pRang = CountdownEffects.hasOwnDeliveredRow(bundle.main, bundle.ctx)
                let pRes: CountdownCallResult = .removed(pRawAtOnce.why.readback, fired: pFired, rang: pRang)
                let mRem = ProductMapping.runModelRecordResult(w, phone: p, result: mRes, byOp: false, cfg)
                let pRem = ProductMapping.runProductRecordResult(bundle, result: pRes, byOp: false, clockShift: clockShift)
                stats.resultChecks += 1
                if mFired != pFired || mRang != pRang {
                    return fail("recordResultInputs(atOnce \(reach))", model: "fired=\(mFired), rang=\(mRang)", product: "fired=\(pFired), rang=\(pRang)")
                }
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

        // 6. Multi-account isolation check whenever `ph.account == .other` (L2 r1 F2):
        //    keep ALL foreign artifacts (R's record, open sign-out, notifications, cards) alongside
        //    `"other"`'s own real fold and local state on the SAME key `mainKey`.
        if ph.account == .other {
            for foreignSignOutOpen in [ph.signOutOpen, true] {
                if let m = checkOtherAccountIsolation(
                    w, phone: p, cfg: cfg, cardOrder: cardOrder,
                    foreignSignOutOpen: foreignSignOutOpen, fail: fail
                ) {
                    return m
                }
            }
        }

        return nil
    }

    private func checkOtherAccountIsolation(
        _ w: World, phone p: Int, cfg: Config, cardOrder: [Int],
        foreignSignOutOpen: Bool,
        fail: (String, String, String) -> Mismatch
    ) -> Mismatch? {
        let ph = w.phones[p]
        let otherBundle = ProductMapping.mapPhoneAsOtherAccount(
            w, phone: p, cfg, tickMs: ProductMapping.defaultTickMs,
            foreignSignOutOpen: foreignSignOutOpen
        )
        let tag = foreignSignOutOpen ? "otherAccount(foreignSignOutOpen)" : "otherAccount"
        let otherDes = ProductMapping.productDesired(otherBundle, cardOrder: cardOrder)
        let otherMainD = CountdownEffects.desired(
            otherBundle.main, otherBundle.ctx, totalLiveCards: otherBundle.totalLiveCards, otherBundle.cfg
        )

        // Foreign pending request must be removed via `.notSignedIn` (not treated as `"other"`'s);
        // absent a foreign pending request, `"other"`'s own held running fold decides normally.
        if ph.request != nil {
            if otherDes.request != .none(.notSignedIn, atOnce: false) || otherDes.add {
                return fail("\(tag).desired.request", "none(.notSignedIn), add=false", "\(otherDes.request), add=\(otherDes.add)")
            }
        } else if w.now(p) != nil {
            if otherDes.request != .ring(redacted: false, late: false) || otherDes.add != ph.notifAuth {
                return fail("\(tag).desired.ownRequest", "ring(false,false), add=\(ph.notifAuth)", "\(otherDes.request), add=\(otherDes.add)")
            }
        } else {
            if otherDes.request != .unknown(redacted: false) || otherDes.add {
                return fail("\(tag).desired.unsampledRequest", "unknown(false), add=false", "\(otherDes.request), add=\(otherDes.add)")
            }
        }

        // Foreign delivered row goes via `signOut.rowRemoved`; absent one, nothing goes.
        if ph.deliveredRow != nil {
            if otherDes.rowGoes != CountdownEffectsRule.signOutRowRemoved {
                return fail("\(tag).desired.rowGoes", CountdownEffectsRule.signOutRowRemoved, String(describing: otherDes.rowGoes))
            }
        } else if otherDes.rowGoes != nil {
            return fail("\(tag).desired.rowGoes", "nil", String(describing: otherDes.rowGoes))
        }

        // Every foreign live card of R ends via `13.4#8a`.
        for c in ph.cards where !otherDes.ends.contains(where: { $0.id == c.id && $0.rule == CountdownEffectsRule.cardWrongAccountOrStop }) {
            return fail("\(tag).desired.ends", "card \(c.id) ends via 13.4#8a", "\(otherDes.ends)")
        }

        // R's foreign App Group record on the same key must never match `"other"`, never render
        // into `"other"`'s card, and must be overwritten (when needed) or deleted by `cardStep`.
        if ph.record != nil {
            if CountdownEffects.recordMatches(otherBundle.main, otherBundle.ctx) {
                return fail("\(tag).recordMatches", "false (foreign record on same key)", "true")
            }
            let probeOtherCard = CountdownCardSnapshot(
                id: "other-probe", key: ProductMapping.mainKey, accountTag: ProductMapping.accountTagOther,
                isPushed: false,
                content: CountdownCardContent(endServerMs: otherBundle.main.fold?.endServerMs ?? ProductMapping.epochMs, zero: false, stamp: ProductMapping.epochSec),
                appliedStamp: ProductMapping.epochSec, staleWallMs: nil, drawn: nil
            )
            if !CountdownEffects.cardDrawsCurrentRecord(probeOtherCard, otherBundle.main, otherBundle.ctx) {
                return fail("\(tag).cardDrawsCurrentRecord", "true (generic, ignoring foreign record)", "false")
            }
            if otherMainD.ends.isEmpty {
                let step = CountdownEffects.cardStep(otherBundle.main, otherMainD, otherBundle.ctx, otherBundle.cfg)
                if otherMainD.needRecord {
                    guard case .writeRecord(let k, let content)? = step,
                          k == ProductMapping.mainKey,
                          content.accountTag == ProductMapping.accountTagOther,
                          content.label == "OtherL"
                    else {
                        return fail("\(tag).cardStep.overwriteForeignRecord", "writeRecord(other)", String(describing: step))
                    }
                } else {
                    guard case .deleteRecord(let k)? = step, k == ProductMapping.mainKey else {
                        return fail("\(tag).cardStep.deleteForeignRecord", "deleteRecord(c)", String(describing: step))
                    }
                }
            }
        }

        // Foreign open sign-out for R must not trigger sign-out `.first` work against `"other"`.
        let firstWork = CountdownEffects.effectWork(
            otherBundle.main, otherBundle.ctx, totalLiveCards: otherBundle.totalLiveCards,
            otherBundle.cfg, scope: .first, reach: .pending
        )
        if firstWork != nil {
            return fail("\(tag).effectWork.first", "nil (foreign signOutOpen isolated)", String(describing: firstWork))
        }

        // Reconcile isolation (G12): foreign request, delivered row, and live cards on the same key
        // must never mutate `"other"`'s `rem`, `seenCardIDs`, `seenLcByCardID`, or `goneBoot`.
        let otherRec = CountdownEffects.reconciled(otherBundle.main, otherBundle.ctx)
        if otherRec.local.rem != .none {
            return fail("\(tag).reconciled.rem", ".none (G12 isolated)", "\(otherRec.local.rem)")
        }
        if !otherRec.local.seenCardIDs.isEmpty || !otherRec.local.seenLcByCardID.isEmpty || otherRec.local.goneBoot != nil {
            return fail(
                "\(tag).reconciled.cards",
                "seen=[], seenLc=[:], goneBoot=nil",
                "seen=\(otherRec.local.seenCardIDs), seenLc=\(otherRec.local.seenLcByCardID), goneBoot=\(String(describing: otherRec.local.goneBoot))"
            )
        }
        // Conversely, if `"other"` had `.armed` locally while only R's foreign request sits on the
        // same key, `"other"` must NOT mistake R's request for its own pending request.
        if ph.request != nil {
            var armedOther = otherBundle.main
            armedOther.local.rem = .armed
            let armedRec = CountdownEffects.reconciled(armedOther, otherBundle.ctx)
            if armedRec.local.rem != .consumed {
                return fail("\(tag).reconciled.armedWithForeignRequest", ".consumed", "\(armedRec.local.rem)")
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
        tracker: ProductWalkTracker, stats: inout Stats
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
                    w, phone: p, op: op, isFast: false, bundle: bundle, clockShift: clockShift,
                    cfg: cfg, tracker: tracker, fail: fail, stats: &stats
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
                // L2 r1 F3 / r2 H1: derive fired independently on each side from its own state.
                let mFired = w.firedEvidence(p)
                let pFired = CountdownEffects.firedEvidence(bundle.main, bundle.ctx)
                let mRes: World.CallResult = .removed(.fired, fired: mFired, rang: false)
                let pRes: CountdownCallResult = .removed(.fired, fired: pFired, rang: false)
                let mRem = ProductMapping.runModelRecordResult(w, phone: p, result: mRes, byOp: false, cfg)
                let pRem = ProductMapping.runProductRecordResult(bundle, result: pRes, byOp: false, clockShift: clockShift)
                stats.resultChecks += 1
                if mFired != pFired { return fail(p, "event.signOutFinish.callResultInputs", model: "fired=\(mFired)", product: "fired=\(pFired)") }
                if mRem != pRem { return fail(p, "event.signOutFinish.recordResult", model: "\(mRem)", product: "\(pRem)") }
            case .drain:
                var after = w
                var dummyCov = Coverage()
                after.apply(.appStep(p), cfg, &dummyCov)
                let afterPh = after.phones[p]
                let pDrain = ProductMapping.productDrainDecision(bundle)
                stats.drainEventChecks += 1
                switch pDrain {
                case .cut(let newCutLc):
                    if afterPh.cutLc != newCutLc || afterPh.actions != ph.actions {
                        return fail(
                            p, "event.drain.cut",
                            model: "cutLc=\(String(describing: afterPh.cutLc)), actions=\(afterPh.actions)",
                            product: "cutLc=\(newCutLc), actions=\(ph.actions)"
                        )
                    }
                case .tap(let action, let clearStop, let markRowAnsweredNothing):
                    let expectedActions = ph.actions + [action]
                    let expectedStopLc: Int? = clearStop ? nil : ph.stopLc
                    let expectedStopMark = clearStop ? false : ph.stopMark
                    let expectedStopRemoveOpen = clearStop ? false : ph.stopRemoveOpen
                    let expectedStopEndOpen = clearStop ? [] : ph.stopEndOpen
                    let expectedRowNothing = ph.rowAnsweredNothing || markRowAnsweredNothing
                    if afterPh.actions != expectedActions
                        || afterPh.stopLc != expectedStopLc
                        || afterPh.stopMark != expectedStopMark
                        || afterPh.stopRemoveOpen != expectedStopRemoveOpen
                        || afterPh.stopEndOpen != expectedStopEndOpen
                        || afterPh.rowAnsweredNothing != expectedRowNothing
                    {
                        return fail(
                            p, "event.drain.tap",
                            model: "actions=\(afterPh.actions), stopLc=\(String(describing: afterPh.stopLc)), stopMark=\(afterPh.stopMark), stopRemoveOpen=\(afterPh.stopRemoveOpen), stopEndOpen=\(afterPh.stopEndOpen), rowNothing=\(afterPh.rowAnsweredNothing)",
                            product: "actions=\(expectedActions), stopLc=\(String(describing: expectedStopLc)), stopMark=\(expectedStopMark), stopRemoveOpen=\(expectedStopRemoveOpen), stopEndOpen=\(expectedStopEndOpen), rowNothing=\(expectedRowNothing)"
                        )
                    }
                case .empty, .blockedWaitingForRead:
                    return fail(p, "event.drain.unexpected", model: "drain ran", product: "\(pDrain)")
                }
            case .promote:
                var after = w
                var dummyCov = Coverage()
                after.apply(.appStep(p), cfg, &dummyCov)
                let afterPh = after.phones[p]
                let pPromote = ProductMapping.productPromoteDecision(bundle)
                stats.promoteEventChecks += 1
                guard let pPromote else {
                    return fail(p, "event.promote.unexpected", model: "promote ran", product: "nil")
                }
                let expectedStopLc: Int? = pPromote.clearStop ? nil : ph.stopLc
                let expectedStopMark = pPromote.clearStop ? false : ph.stopMark
                let expectedStopRemoveOpen = pPromote.clearStop ? false : ph.stopRemoveOpen
                let expectedStopEndOpen = pPromote.clearStop ? [] : ph.stopEndOpen
                if afterPh.actions != pPromote.updatedActions
                    || afterPh.stopLc != expectedStopLc
                    || afterPh.stopMark != expectedStopMark
                    || afterPh.stopRemoveOpen != expectedStopRemoveOpen
                    || afterPh.stopEndOpen != expectedStopEndOpen
                {
                    return fail(
                        p, "event.promote",
                        model: "actions=\(afterPh.actions), stopLc=\(String(describing: afterPh.stopLc)), stopMark=\(afterPh.stopMark), stopRemoveOpen=\(afterPh.stopRemoveOpen), stopEndOpen=\(afterPh.stopEndOpen)",
                        product: "actions=\(pPromote.updatedActions), stopLc=\(String(describing: expectedStopLc)), stopMark=\(expectedStopMark), stopRemoveOpen=\(expectedStopRemoveOpen), stopEndOpen=\(expectedStopEndOpen)"
                    )
                }
            case .leaveCut:
                var after = w
                var dummyCov = Coverage()
                after.apply(.appStep(p), cfg, &dummyCov)
                let afterPh = after.phones[p]
                let pLeaveCut = ProductMapping.productLeaveCutDecision(bundle)
                stats.leaveCutEventChecks += 1
                guard let pLeaveCut else {
                    return fail(p, "event.leaveCut.unexpected", model: "leaveCut ran", product: "nil")
                }
                let appendedCut = afterPh.journal.last == Entry(lc: pLeaveCut.cutLc, kind: .cut)
                if !appendedCut
                    || afterPh.leavesCut != pLeaveCut.newLeavesCut
                    || afterPh.cutLc != pLeaveCut.cutLc
                    || afterPh.nextLc != pLeaveCut.newNextLc
                {
                    return fail(
                        p, "event.leaveCut",
                        model: "journalLast=\(String(describing: afterPh.journal.last)), leavesCut=\(afterPh.leavesCut), cutLc=\(String(describing: afterPh.cutLc)), nextLc=\(afterPh.nextLc)",
                        product: "\(pLeaveCut)"
                    )
                }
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
                    w, phone: p, op: op, isFast: true, bundle: bundle, clockShift: clockShift,
                    cfg: cfg, tracker: tracker, fail: fail, stats: &stats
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

            // L2 r1 F3 / r2 H1: derive first-removal, fired, and rang independently on each side.
            var stoppedModel = w
            stoppedModel.phones[p].stopMark = true
            let mHasFirstRemoval: Bool = if case .now? = stoppedModel.effectWork(p, cfg, .atOnce, reach: .owned) { true } else { false }
            let mFired = mHasFirstRemoval ? w.firedEvidence(p) : false
            let mRang = fromRow || ph.deliveredRow != nil
            let mRes: World.CallResult = .removed(.fired, fired: mFired, rang: mRang)
            let mRem = ProductMapping.runModelRecordResult(w, phone: p, result: mRes, byOp: false, cfg)

            var stoppedInput = bundle.main
            stoppedInput.local.stopMark = true
            let pHasFirstRemoval: Bool = if case .now? = CountdownEffects.effectWork(
                stoppedInput, bundle.ctx, totalLiveCards: 0, bundle.cfg, scope: .atOnce, reach: .owned
            ) { true } else { false }
            let pFired = pHasFirstRemoval ? CountdownEffects.firedEvidence(bundle.main, bundle.ctx) : false
            let pRang = fromRow || CountdownEffects.hasOwnDeliveredRow(bundle.main, bundle.ctx)
            let pRes: CountdownCallResult = .removed(.fired, fired: pFired, rang: pRang)
            let pRem = ProductMapping.runProductRecordResult(bundle, result: pRes, byOp: false, clockShift: clockShift)

            stats.resultChecks += 1
            if mFired != pFired || mRang != pRang {
                return fail(p, "event.cant.callResultInputs", model: "fired=\(mFired), rang=\(mRang)", product: "fired=\(pFired), rang=\(pRang)")
            }
            if mRem != pRem { return fail(p, "event.cant.recordResult", model: "\(mRem)", product: "\(pRem)") }

        case .takeTap(let p):
            guard let waiting = w.phones[p].waiting.first, waiting.value == .cant, w.signedInR(p) else { return nil }
            let ph = w.phones[p]
            let clockShift = w.now(p).map { $0 - w.server.now } ?? 0
            let bundle = ProductMapping.mapPhone(w, phone: p, cfg)

            // L2 r1 F3 / r2 H1: derive first-removal, fired, and rang strictly from each side's
            // own state (product reads its own arrival-time observation, never model `waiting`).
            var stoppedModel = w
            stoppedModel.phones[p].stopMark = true
            let mHasFirstRemoval: Bool = if case .now? = stoppedModel.effectWork(p, cfg, .atOnce, reach: .owned) { true } else { false }
            let mFired = waiting.fired || (mHasFirstRemoval && w.firedEvidence(p))
            let mRang = waiting.fromRow || waiting.rang || ph.deliveredRow != nil
            let mRes: World.CallResult = .removed(.fired, fired: mFired, rang: mRang)
            let mRem = ProductMapping.runModelRecordResult(w, phone: p, result: mRes, byOp: false, cfg)

            guard let pWaiting = tracker.peekWaiting(phone: p) else {
                return fail(p, "event.takeTapCant.productWaitingMissing", model: "\(waiting)", product: "nil")
            }
            var stoppedInput = bundle.main
            stoppedInput.local.stopMark = true
            let pHasFirstRemoval: Bool = if case .now? = CountdownEffects.effectWork(
                stoppedInput, bundle.ctx, totalLiveCards: 0, bundle.cfg, scope: .atOnce, reach: .owned
            ) { true } else { false }
            let pFired = pWaiting.fired || (pHasFirstRemoval && CountdownEffects.firedEvidence(bundle.main, bundle.ctx))
            let pRang = pWaiting.fromRow || pWaiting.rang || CountdownEffects.hasOwnDeliveredRow(bundle.main, bundle.ctx)
            let pRes: CountdownCallResult = .removed(.fired, fired: pFired, rang: pRang)
            let pRem = ProductMapping.runProductRecordResult(bundle, result: pRes, byOp: false, clockShift: clockShift)

            stats.resultChecks += 1
            if mFired != pFired || mRang != pRang {
                return fail(p, "event.takeTapCant.callResultInputs", model: "fired=\(mFired), rang=\(mRang)", product: "fired=\(pFired), rang=\(pRang)")
            }
            if mRem != pRem { return fail(p, "event.takeTapCant.recordResult", model: "\(mRem)", product: "\(pRem)") }

        default:
            break
        }
        return nil
    }

    private func compareOpFinishWrites(
        _ w: World, phone p: Int, op: Op, isFast: Bool, bundle: ProductMapping.ProductBundle,
        clockShift: Int, cfg: Config, tracker: ProductWalkTracker,
        fail: (Int, String, String, String) -> Mismatch,
        stats: inout Stats
    ) -> Mismatch? {
        let ph = w.phones[p]
        switch op.kind {
        case .remAdd:
            // L2 r1 F3 / r2 H1: derive pending and fired strictly from each side's own state
            // (product uses its own tracked fire observation and `firedEvidence`, never `op.sawFire`).
            let mLanded = w.pending(p)
            let mFired = op.sawFire || w.firedEvidence(p)
            let mRes: World.CallResult = .added(pending: mLanded, failed: op.failed, fired: mFired)
            let pLanded = CountdownEffects.isPending(bundle.main)
            let pFired = tracker.opSawFire(phone: p, isFast: isFast) || CountdownEffects.firedEvidence(bundle.main, bundle.ctx)
            let pRes: CountdownCallResult = .added(pending: pLanded, failed: op.failed, fired: pFired)
            let mRem = ProductMapping.runModelRecordResult(w, phone: p, result: mRes, byOp: true, cfg)
            let pRem = ProductMapping.runProductRecordResult(bundle, result: pRes, byOp: true, clockShift: clockShift)
            stats.resultChecks += 1
            if mLanded != pLanded || mFired != pFired {
                return fail(
                    p, "event.remAdd.callResultInputs",
                    "pending=\(mLanded), fired=\(mFired)",
                    "pending=\(pLanded), fired=\(pFired)"
                )
            }
            if mRem != pRem { return fail(p, "event.remAdd.recordResult", "\(mRem)", "\(pRem)") }
            if pLanded && pRem == .armed {
                stats.productRulesHit.insert(CountdownEffectsRule.armed)
                if ph.everArmed { stats.productRulesHit.insert(CountdownEffectsRule.rearmed) }
            }
        case .remRemove(let rb, _, _, let andThen):
            // L2 r1 F3 / r2 H1: derive fired and rang strictly from each side's own state
            // (product uses phase-0 `CountdownEffects.firedEvidence`, never `op.sawFire`).
            let mFired = op.sawFire
            let mRang = ph.deliveredRow != nil
            let mRes: World.CallResult = .removed(rb, fired: mFired, rang: mRang)
            let pFired = tracker.opSawFire(phone: p, isFast: isFast)
            let pRang = CountdownEffects.hasOwnDeliveredRow(bundle.main, bundle.ctx)
            let pRes: CountdownCallResult = .removed(ProductMapping.mapReadback(rb), fired: pFired, rang: pRang)
            let mRem = ProductMapping.runModelRecordResult(w, phone: p, result: mRes, byOp: true, cfg)
            let pRem = ProductMapping.runProductRecordResult(bundle, result: pRes, byOp: true, clockShift: clockShift)
            stats.resultChecks += 1
            if mFired != pFired || mRang != pRang {
                return fail(
                    p, "event.remRemove.callResultInputs",
                    "fired=\(mFired), rang=\(mRang)",
                    "fired=\(pFired), rang=\(pRang)"
                )
            }
            if mRem != pRem { return fail(p, "event.remRemove.recordResult", "\(mRem)", "\(pRem)") }
            if let t = andThen, mRem == .none, !ph.stopMark, !ph.nseMark {
                var afterModel = w
                afterModel.recordResult(p, mRes, byOp: true, cfg)
                var afterBundle = bundle
                CountdownEffects.recordResult(&afterBundle.main.local, result: pRes, byOp: true)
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
