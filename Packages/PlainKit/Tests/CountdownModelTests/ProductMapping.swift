import Foundation
@testable import Messages

// Pure bidirectional mapping between the executable countdown model (`World`, `Phone`, `Config`,
// `Desired`, `Work`, `AtOnce`, `Rem`) and the product reconcile core (`CountdownEffects`,
// `CountdownEffectsTypes`). Used by `DifferentialTests` to prove the port matches the model on
// every reachable state of `ExplorerTests`'s seeded walks.
//
// Time units:
// - Primary mapping uses `tick * 1_000` ms (1 tick = 1 s) around a positive `epochMs` base so tick
//   0 is strictly positive (product treats `deliveredRow.endServerMs == 0` as absent) and negative
//   derived wall values (e.g. `end - serverMinusWall < 0`) never underflow `UInt64`.
// - Because `CountdownChoices.dueWindowMs` is 2_000 ms (2 s), a 2 s tolerance swallows 1-tick and
//   2-tick differences at 1_000 ms/tick; `DifferentialTests` therefore checks exact equivalence at
//   `tick * 1_000` (`dueWindowMs = 0`, `lateGraceStepMs = 1_000`) AND checks 2 s tolerance
//   invariance at `tick * 10_000` (`dueWindowMs = CountdownChoices.dueWindowMs` = 2_000 ms,
//   `lateGraceStepMs = 10_000`) matching the model's coarse-tick regime (where 1 tick >> 2 s).
//
// Approved departures (lead, 2026-12-13; docs/decisions.md / build/l2-design-plan.md):
// 1. Row 8 drain stand-in: model `fullReadLc >= c.seenLc` maps to product `drainsCompleted > seenDrain`
//    by setting `drainsCompleted = fullReadLc + 1` and `seenDrainByCardID[id] = c.seenLc`.
// 2. Delete Conversation local card end: model keeps `f.held = true` with `f.deleted = true`, so
//    passing both flags makes both model and product emit `13.4#7` when the message is deleted.
// 3. Message-edit delivered row rule (`edit.deliveredRowGoes`): model has no edits; `deliveredRow.body`
//    is left empty so this outside-the-model rule never triggers on model states.

enum ProductMapping {
    static let accountTagR = "R"
    static let accountTagOther = "other"
    static let mainKey = "c"
    static let strayKey = "stray"

    /// Positive epoch base (1_000_000 s in ms) so tick 0 maps above 0 and derived negative wall
    /// offsets never clamp at 0 in `UInt64`.
    static let epochMs: UInt64 = 1_000_000_000
    static let epochSec: Int64 = 1_000_000

    /// Default model-tick-to-ms factor (`tick * 1_000`).
    static let defaultTickMs: UInt64 = 1_000
    /// Coarse tick scale (> 2 s) for verifying that the product's 2 s tolerance never alters any
    /// whole-tick decision.
    static let toleranceTickMs: UInt64 = 10_000

    /// Precomputed zero-padded card IDs (`"000000"`, `"000001"`, ...) so String sort order matches
    /// numeric `Int` card ID order with zero `String(format:)` heap overhead on the hot path.
    private static let cardIDTable: [String] = (0...128).map { id in
        let s = String(id)
        return s.count >= 6 ? s : String(repeating: "0", count: 6 - s.count) + s
    }

    static func cardID(for id: Int) -> String {
        if id >= 0 && id < cardIDTable.count { return cardIDTable[id] }
        let s = String(id)
        return s.count >= 6 ? s : String(repeating: "0", count: 6 - s.count) + s
    }

    static func modelCardID(from id: String) -> Int? { Int(id) }

    // MARK: Unit Conversions

    static func toMs(_ tick: Int, tickMs: UInt64) -> UInt64 {
        let delta = Int64(tick) * Int64(tickMs)
        return delta >= 0 ? epochMs + UInt64(delta) : epochMs - UInt64(-delta)
    }

    static func fromMs(_ ms: UInt64, tickMs: UInt64) -> Int {
        let diff = Int64(bitPattern: ms &- epochMs)
        return Int(diff / Int64(tickMs))
    }

    static func toStamp(_ tick: Int, tickMs: UInt64) -> Int64 {
        epochSec + Int64(tick) * Int64(tickMs / 1_000)
    }

    static func fromStamp(_ stamp: Int64, tickMs: UInt64) -> Int {
        Int((stamp - epochSec) / Int64(tickMs / 1_000))
    }

    static func toOffsetMs(_ offsetTicks: Int, tickMs: UInt64) -> Int64 {
        Int64(offsetTicks) * Int64(tickMs)
    }

    static func fromOffsetMs(_ offsetMs: Int64, tickMs: UInt64) -> Int {
        Int(offsetMs / Int64(tickMs))
    }

    // MARK: Config & Input Mapping

    struct ProductBundle: Sendable {
        var ctx: CountdownPhoneContext
        var main: CountdownKeyInput
        var stray: CountdownKeyInput?
        var totalLiveCards: Int
        var cfg: CountdownEffectsConfig
        var tickMs: UInt64
    }

    static func mapConfig(
        _ cfg: Config, tickMs: UInt64 = defaultTickMs, dueWindowMs: UInt64 = 0
    ) -> CountdownEffectsConfig {
        CountdownEffectsConfig(
            settleAfterMs: UInt64(cfg.settleAfter) * tickMs,
            lateReminderGraceMs: UInt64(cfg.grace) * tickMs,
            minLeadReminderMs: UInt64(cfg.minLeadReminder) * tickMs,
            minLeadCardMs: UInt64(cfg.minLeadCard) * tickMs,
            dueWindowMs: dueWindowMs,
            reminderBudget: CountdownChoices.reminderBudget,
            maxActivities: 2,
            stampMarginSeconds: Int64(tickMs / 1_000),
            endStampOffsetSeconds: CountdownChoices.endStampOffsetSeconds,
            stopFastPathDeadlineMs: CountdownChoices.stopFastPathDeadlineMs,
            lateGraceStepMs: tickMs
        )
    }

    static func mapPhone(
        _ w: World, phone p: Int, _ cfg: Config, tickMs: UInt64 = defaultTickMs, dueWindowMs: UInt64 = 0
    ) -> ProductBundle {
        let ph = w.phones[p]
        let f = w.fold(p, cfg)
        let n = w.now(p)
        let clockShift = n.map { $0 - w.server.now } ?? 0
        let startMs = toMs(w.server.log[0].at, tickMs: tickMs)

        // Model `Acct` tests R's perspective ("is R signed in?"): `.none` and `.other` both mean
        // R is not signed in. Multi-account isolation under `signedInAccountTag = "other"` is
        // separately verified via `mapPhoneAsOtherAccount` whenever `ph.account == .other`.
        let ctx = CountdownPhoneContext(
            signedInAccountTag: ph.account == .r ? accountTagR : nil,
            signOutOpenForAccountTag: ph.signOutOpen ? accountTagR : nil,
            serverNowMs: n.map { toMs($0, tickMs: tickMs) },
            wallNowMs: toMs(w.server.now + ph.wallOffset, tickMs: tickMs),
            bootSession: Int64(ph.boot),
            isForeground: ph.app == .foreground,
            unlocked: ph.unlocked,
            notifAuth: ph.notifAuth,
            laAuth: ph.laAuth,
            showPreviewsAlways: true,
            startRefused: ph.startRefused,
            // Row 8 drain-start-generation mapping (§13.4 row 8):
            // model `ph.nextLc` starts at 1, `r.lc = ph.nextLc; ph.nextLc += 1` at read start,
            // `c.seenLc = ph.nextLc` on first sighting, and `ph.fullReadLc = max(fullReadLc, r.lc)`
            // on read completion. Mapping `drainStartGeneration = ph.nextLc - 1`,
            // `completedDrainStartGeneration = ph.fullReadLc`, and `seenDrain = c.seenLc - 1`
            // makes `completedDrainStartGeneration > seenDrain` iff `ph.fullReadLc >= c.seenLc`
            // and `reconciled` assigns `seenDrain = ph.nextLc - 1` (exact isomorphism).
            drainsCompleted: ph.fullReadLc,
            openConversationID: nil,
            drainStartGeneration: ph.nextLc - 1
        )

        var foldSnap = CountdownFoldSnapshot(
            key: mainKey,
            conversationID: "conv",
            messageID: "msg",
            thread: nil,
            title: "T",
            senderName: "S",
            senderAccountID: "s",
            isGroup: false,
            label: "L",
            seq: 1,
            startServerMs: startMs,
            endServerMs: toMs(f.end, tickMs: tickMs),
            state: mapCState(f.state),
            held: f.held,
            void: f.void,
            member: f.member,
            deleted: f.deleted,
            isMine: false,
            provisional: false,
            senderLeft: false,
            goingNames: [],
            effectiveAnswer: nil,
            selectionAnswer: nil,
            isHidden: ph.hidden,
            isMuted: ph.muted,
            senderBlocked: ph.blocked,
            isSuppressed: !w.lifted(p, cfg),
            historyIncomplete: ph.historyIncomplete
        )
        setFoldAnswers(&foldSnap, effective: w.effective(p, cfg).0, selection: w.selection(p, cfg).0)

        var mainSeenDrain: [String: Int] = [:]
        var mainCards: [CountdownCardSnapshot] = []
        var strayCards: [CountdownCardSnapshot] = []
        var straySeenDrain: [String: Int] = [:]
        for c in ph.cards {
            let cid = cardID(for: c.id)
            if c.stray {
                strayCards.append(mapCard(c, key: strayKey, startServerMs: startMs, tickMs: tickMs))
                if let slc = c.seenLc { straySeenDrain[cid] = slc - 1 }
            } else {
                mainCards.append(mapCard(c, key: mainKey, startServerMs: startMs, tickMs: tickMs))
                if let slc = c.seenLc { mainSeenDrain[cid] = slc - 1 }
            }
        }

        let mainLocal = CountdownLocalState(
            rem: mapRem(ph.rem, clockShift: clockShift, tickMs: tickMs),
            // Model stores `remFire` in true server time and compares `remFire <= server.now`;
            // shifting by `now(p) - server.now` places it in Plain's server clock so
            // `remFireServerMs <= serverNowMs` iff `remFire <= server.now`.
            remFireServerMs: toMs(ph.remFire + clockShift, tickMs: tickMs),
            remRedacted: ph.remRedacted,
            verificationEndServerMs: ph.verificationEnd.map { toMs($0, tickMs: tickMs) },
            stopMark: ph.stopMark,
            stopRemoveOpen: ph.stopRemoveOpen,
            stopEndOpen: ph.stopEndOpen.isEmpty ? [] : ph.stopEndOpen.map { cardID(for: $0) },
            nseMark: ph.nseMark,
            seenCardIDs: ph.seen.isEmpty ? [] : ph.seen.compactMap { $0 == World.strayId ? nil : cardID(for: $0) },
            seenBoot: Int64(ph.seenBoot),
            seenDrainByCardID: mainSeenDrain,
            goneBoot: ph.goneBoot.map { Int64($0) },
            endingCardIDs: ph.ending.isEmpty ? [] : ph.ending.compactMap { $0 == World.strayId ? nil : cardID(for: $0) },
            verifiedCardIDs: ph.verified.isEmpty ? [] : ph.verified.compactMap { $0 == World.strayId ? nil : cardID(for: $0) },
            startIntentCardID: ph.startIntent.map { cardID(for: $0) },
            deliveredEndServerMs: ph.deliveredRow != nil ? toMs(ph.deliveredEnd, tickMs: tickMs) : nil,
            // Model clears `chatOpened` only on next `fire`; it is only read while `deliveredRow != nil`.
            chatOpened: ph.deliveredRow != nil && ph.chatOpened,
            rowAnsweredNothing: ph.rowAnsweredNothing
        )

        let reqID = CountdownEffects.reminderID(accountTag: accountTagR, key: mainKey)
        let pendingReq: CountdownRequestSnapshot? = ph.request.map { r in
            CountdownRequestSnapshot(
                id: reqID,
                key: mainKey,
                accountTag: accountTagR,
                fireWallMs: toMs(r.fire + ph.wallOffset, tickMs: tickMs),
                endServerMs: toMs(r.end, tickMs: tickMs),
                redacted: r.redacted,
                dueOpen: r.dueOpen,
                title: "",
                subtitle: "",
                body: ""
            )
        }

        // Approved departure #3: `body: ""` so outside-the-model `edit.deliveredRowGoes` never triggers.
        let deliveredRow: CountdownDeliveredRowSnapshot? = ph.deliveredRow.map { words in
            CountdownDeliveredRowSnapshot(
                id: reqID,
                key: mainKey,
                accountTag: accountTagR,
                words: mapWords(words),
                endServerMs: toMs(ph.deliveredEnd, tickMs: tickMs),
                body: ""
            )
        }

        let record: CountdownRecordContent? = ph.record.map {
            mapRecord($0, accountTag: accountTagR, key: mainKey, startServerMs: startMs, tickMs: tickMs)
        }

        let inFlight = mapInFlight(ph)
        let mainRedrawPending: Set<String> = ph.redrawPending.isEmpty
            ? []
            : Set(ph.redrawPending.compactMap { $0 == World.strayId ? nil : cardID(for: $0) })

        let mainInput = CountdownKeyInput(
            key: mainKey,
            fold: foldSnap,
            local: mainLocal,
            pendingRequest: pendingReq,
            deliveredRow: deliveredRow,
            liveCards: mainCards,
            record: record,
            inFlightNotifications: inFlight,
            addCallbackPending: w.callbackPending(p, add: true),
            redrawPendingCardIDs: mainRedrawPending,
            conversationLeft: !f.member
        )

        let strayID = cardID(for: World.strayId)
        let hasStray = !strayCards.isEmpty || ph.seen.contains(World.strayId) || ph.ending.contains(World.strayId)
        let strayInput: CountdownKeyInput? = hasStray
            ? CountdownKeyInput(
                key: strayKey,
                fold: nil,
                local: CountdownLocalState(
                    seenCardIDs: ph.seen.contains(World.strayId) ? [strayID] : [],
                    seenBoot: Int64(ph.seenBoot),
                    seenDrainByCardID: straySeenDrain,
                    endingCardIDs: ph.ending.contains(World.strayId) ? [strayID] : []
                ),
                pendingRequest: nil,
                deliveredRow: nil,
                liveCards: strayCards,
                record: nil,
                inFlightNotifications: CountdownInFlightNotifications(),
                addCallbackPending: false,
                redrawPendingCardIDs: [],
                conversationLeft: !f.member
            )
            : nil

        return ProductBundle(
            ctx: ctx,
            main: mainInput,
            stray: strayInput,
            totalLiveCards: ph.cards.count,
            cfg: mapConfig(cfg, tickMs: tickMs, dueWindowMs: dueWindowMs),
            tickMs: tickMs
        )
    }

    /// Maps a phone with `ph.account == .other` from account `"other"`'s own store perspective
    /// while preserving EVERY foreign artifact from account `"R"` (R's App Group record, R's open
    /// sign-out intent, R's pending request, R's delivered row, and R's live cards) AND supplying
    /// a real second-account fold and local state on the SAME key `mainKey`, so any cross-account
    /// leak or same-key collision surfaces as a mismatch (L2 r1 F2).
    static func mapPhoneAsOtherAccount(
        _ w: World, phone p: Int, _ cfg: Config, tickMs: UInt64 = defaultTickMs,
        foreignSignOutOpen: Bool? = nil
    ) -> ProductBundle {
        var b = mapPhone(w, phone: p, cfg, tickMs: tickMs, dueWindowMs: 0)
        let ph = w.phones[p]
        let startMs = toMs(w.server.log[0].at, tickMs: tickMs)
        let baseNow = w.now(p) ?? w.server.now
        let otherEndMs = toMs(baseNow + max(cfg.minLeadCard, cfg.minLeadReminder) + 2, tickMs: tickMs)
        b.ctx.signedInAccountTag = accountTagOther
        // Preserve R's open sign-out intent instead of wiping it.
        b.ctx.signOutOpenForAccountTag = (foreignSignOutOpen ?? ph.signOutOpen) ? accountTagR : nil
        // Keep R's foreign App Group record (`b.main.record`), pendingRequest, deliveredRow, and
        // liveCards intact, while giving `"other"` its own real held running fold and local state
        // on the SAME `mainKey` (`"c"`).
        b.main.fold = CountdownFoldSnapshot(
            key: mainKey,
            conversationID: "conv-other",
            messageID: "msg-other",
            thread: nil,
            title: "OtherT",
            senderName: "OtherS",
            senderAccountID: "other-s",
            isGroup: false,
            label: "OtherL",
            seq: 1,
            startServerMs: startMs,
            endServerMs: otherEndMs,
            state: .running,
            held: true,
            void: false,
            member: true,
            deleted: false,
            isMine: false,
            provisional: false,
            senderLeft: false,
            goingNames: [],
            effectiveAnswer: .going,
            selectionAnswer: .going,
            isHidden: false,
            isMuted: false,
            senderBlocked: false,
            isSuppressed: false,
            historyIncomplete: false
        )
        b.main.local = CountdownLocalState(
            rem: .none,
            remFireServerMs: nil,
            remRedacted: false,
            verificationEndServerMs: otherEndMs,
            seenCardIDs: [],
            seenBoot: Int64(ph.boot),
            seenDrainByCardID: [:],
            goneBoot: nil
        )
        b.main.conversationLeft = false
        b.stray?.conversationLeft = false
        return b
    }

    // MARK: Comparable Output Types

    struct ComparableDesired: Equatable, Sendable, CustomStringConvertible {
        var request: Desired.Request
        var add: Bool
        var rowGoes: String?
        var ends: [Desired.CardEnd]
        var needRecord: Bool
        var start: Bool

        var description: String {
            "Desired(request: \(request), add: \(add), rowGoes: \(String(describing: rowGoes)), ends: \(ends), needRecord: \(needRecord), start: \(start))"
        }
    }

    struct ComparableRecordFields: Equatable, Sendable, CustomStringConvertible {
        var words: Words
        var sel: Ans
        var buttons: Bool
        var offset: Int

        var description: String {
            "Record(words: \(words), sel: \(sel), buttons: \(buttons), offset: \(offset))"
        }
    }

    enum ComparableWork: Equatable, Sendable, CustomStringConvertible {
        case now(AtOnce)
        case remAdd(fire: Int, redacted: Bool, rule: String)
        case remRemove(Readback, stop: Bool, delivered: Bool, andThenFire: Int?, andThenRedacted: Bool?, rule: String)
        case rowRemove(rule: String)
        case cardEnd(id: Int, stop: Bool, rule: String)
        case cardStart(w: Int, rule: String)
        case cardRedraw(id: Int, contentE: Int, contentZ: Bool, stamp: Int, staleWall: Int, rule: String)
        case writeRecord(ComparableRecordFields)
        case deleteRecord

        var ruleName: String? {
            switch self {
            case .now(let a): a.why.rule
            case .remAdd(_, _, let r), .remRemove(_, _, _, _, _, let r), .rowRemove(let r),
                 .cardEnd(_, _, let r), .cardStart(_, let r), .cardRedraw(_, _, _, _, _, let r): r
            case .writeRecord, .deleteRecord: nil
            }
        }

        var description: String {
            switch self {
            case .now(let a): "now(\(a))"
            case .remAdd(let f, let r, let rule): "remAdd(fire: \(f), redacted: \(r), rule: \(rule))"
            case .remRemove(let rb, let s, let d, let tf, let tr, let rule):
                "remRemove(\(rb), stop: \(s), delivered: \(d), then: \(String(describing: tf))/\(String(describing: tr)), rule: \(rule))"
            case .rowRemove(let rule): "rowRemove(\(rule))"
            case .cardEnd(let id, let s, let rule): "cardEnd(\(id), stop: \(s), rule: \(rule))"
            case .cardStart(let w, let rule): "cardStart(w: \(w), rule: \(rule))"
            case .cardRedraw(let id, let e, let z, let st, let sw, let rule):
                "cardRedraw(\(id), e: \(e), z: \(z), stamp: \(st), staleWall: \(sw), rule: \(rule))"
            case .writeRecord(let rec): "writeRecord(\(rec))"
            case .deleteRecord: "deleteRecord"
            }
        }
    }

    struct ComparableReconcile: Equatable, Sendable, CustomStringConvertible {
        var rem: Rem
        var remRedacted: Bool
        var remFire: Int?
        var verificationEnd: Int?
        var stopRemoveOpen: Bool
        var stopEndOpen: [Int]
        var seen: [Int]
        var seenBoot: Int
        var goneBoot: Int?
        var ending: [Int]
        var startIntent: Int?
        var rulesHit: [String]

        var description: String {
            "Reconcile(rem: \(rem), remRedacted: \(remRedacted), remFire: \(String(describing: remFire)), verificationEnd: \(String(describing: verificationEnd)), stopRemoveOpen: \(stopRemoveOpen), stopEndOpen: \(stopEndOpen), seen: \(seen), seenBoot: \(seenBoot), goneBoot: \(String(describing: goneBoot)), ending: \(ending), startIntent: \(String(describing: startIntent)), rulesHit: \(rulesHit))"
        }
    }

    struct ComparableRemRecord: Equatable, Sendable, CustomStringConvertible {
        var rem: Rem
        var remFire: Int
        var remRedacted: Bool
        var verificationEnd: Int?

        var description: String {
            "RemRecord(rem: \(rem), remFire: \(remFire), remRedacted: \(remRedacted), verificationEnd: \(String(describing: verificationEnd)))"
        }
    }

    // MARK: Output Normalization (Model & Product -> Comparable)

    static func modelDesired(_ w: World, phone p: Int, _ cfg: Config) -> ComparableDesired {
        let d = w.desired(p, cfg)
        // Product deduplicates `ends` by first (highest-priority) rule per card ID
        // (`CountdownEffects.swift` `endedIDs`; pinned by `CountdownEffectsCoreTests.r5StopEndsEveryLocalCardFirst`).
        var seen = Set<Int>()
        var dedupEnds: [Desired.CardEnd] = []
        for e in d.ends where seen.insert(e.id).inserted { dedupEnds.append(e) }
        return ComparableDesired(
            request: d.request, add: d.add, rowGoes: d.rowGoes,
            ends: dedupEnds, needRecord: d.needRecord, start: d.start
        )
    }

    static func productDesired(_ bundle: ProductBundle, cardOrder: [Int]) -> ComparableDesired {
        let mainD = CountdownEffects.desired(
            bundle.main, bundle.ctx, totalLiveCards: bundle.totalLiveCards, bundle.cfg
        )
        var ends = mainD.ends.compactMap { e -> Desired.CardEnd? in
            guard let id = modelCardID(from: e.id) else { return nil }
            return Desired.CardEnd(id: id, rule: e.rule)
        }
        if let stray = bundle.stray {
            let strayD = CountdownEffects.desired(
                stray, bundle.ctx, totalLiveCards: bundle.totalLiveCards, bundle.cfg
            )
            let strayEnds = strayD.ends.compactMap { e -> Desired.CardEnd? in
                guard let id = modelCardID(from: e.id) else { return nil }
                return Desired.CardEnd(id: id, rule: e.rule)
            }
            if !strayEnds.isEmpty {
                ends = mergeEnds(main: ends, stray: strayEnds, cardOrder: cardOrder)
            }
        }
        return ComparableDesired(
            request: unmapDesiredRequest(mainD.request),
            add: mainD.add,
            rowGoes: mainD.rowGoesRule,
            ends: ends,
            needRecord: mainD.needRecord,
            start: mainD.start
        )
    }

    static func productOwedAtOnce(_ bundle: ProductBundle, reach: Reach) -> AtOnce? {
        CountdownEffects.owedAtOnce(bundle.main, bundle.ctx, bundle.cfg, reach: mapReach(reach))
            .map(unmapAtOnce)
    }

    static func modelStopStep(_ w: World, phone p: Int, _ cfg: Config, reach: Reach) -> ComparableWork? {
        guard let work = w.stopStep(p, reach: reach) else { return nil }
        return normalizeModelWork(work, w, phone: p, cfg)
    }

    static func productStopStep(
        _ bundle: ProductBundle, reach: Reach, clockShift: Int
    ) -> ComparableWork? {
        guard let work = CountdownEffects.stopStep(bundle.main, reach: mapReach(reach)) else { return nil }
        return unmapWork(work, tickMs: bundle.tickMs, clockShift: clockShift)
    }

    static func modelEffectWork(
        _ w: World, phone p: Int, _ cfg: Config, scope: Scope, reach: Reach
    ) -> ComparableWork? {
        guard let work = w.effectWork(p, cfg, scope, reach: reach) else { return nil }
        return normalizeModelWork(work, w, phone: p, cfg)
    }

    static func productEffectWork(
        _ bundle: ProductBundle, scope: Scope, reach: Reach, cardOrder: [Int], clockShift: Int
    ) -> ComparableWork? {
        let pScope = mapScope(scope)
        let pReach = mapReach(reach)
        let mainWork = CountdownEffects.effectWork(
            bundle.main, bundle.ctx, totalLiveCards: bundle.totalLiveCards, bundle.cfg,
            scope: pScope, reach: pReach
        ).map { unmapWork($0, tickMs: bundle.tickMs, clockShift: clockShift) }

        guard scope == .first || scope == .pass, let stray = bundle.stray else { return mainWork }
        let rawStrayWork = CountdownEffects.effectWork(
            stray, bundle.ctx, totalLiveCards: bundle.totalLiveCards, bundle.cfg,
            scope: pScope, reach: pReach
        ).map { unmapWork($0, tickMs: bundle.tickMs, clockShift: clockShift) }

        // Model `cardsOfR` excludes `c.stray` so the model never redraws a stray card; only
        // stray card ends (`signOut.end`, `13.4#8a`, `13.4#8end`) participate in model `effectWork`.
        let strayWork: ComparableWork?
        if case .cardEnd? = rawStrayWork { strayWork = rawStrayWork } else { strayWork = nil }
        guard let s = strayWork else { return mainWork }
        guard let m = mainWork else { return s }

        return pickHigherPriorityWork(main: m, stray: s, cardOrder: cardOrder)
    }

    static func modelReconciled(_ w: World, phone p: Int, _ cfg: Config) -> ComparableReconcile {
        let before = w.phones[p]
        let after = w.reconciled(p, cfg)
        var rules: [String] = []
        if case .armed = before.rem, after.rem == .consumed { rules.append("13.3#5") }
        if before.goneBoot != after.goneBoot { rules.append("13.4#11") }
        return ComparableReconcile(
            rem: after.rem,
            remRedacted: after.remRedacted,
            remFire: (w.now(p) != nil || before.rem != .none) ? after.remFire : nil,
            verificationEnd: after.verificationEnd,
            stopRemoveOpen: after.stopRemoveOpen,
            stopEndOpen: after.stopEndOpen,
            seen: after.seen.filter { $0 != World.strayId },
            seenBoot: after.seenBoot,
            goneBoot: after.goneBoot,
            ending: after.ending.filter { $0 != World.strayId },
            startIntent: after.startIntent,
            rulesHit: rules
        )
    }

    static func productReconciled(_ bundle: ProductBundle, clockShift: Int, sampled: Bool) -> ComparableReconcile {
        let beforeRem = bundle.main.local.rem
        let out = CountdownEffects.reconciled(bundle.main, bundle.ctx)
        let loc = out.local
        let remFire: Int?
        if sampled || beforeRem != .none {
            remFire = loc.remFireServerMs.map { fromMs($0, tickMs: bundle.tickMs) - clockShift }
        } else {
            remFire = nil
        }
        return ComparableReconcile(
            rem: unmapRem(loc.rem, clockShift: clockShift, tickMs: bundle.tickMs),
            remRedacted: loc.remRedacted,
            remFire: remFire,
            verificationEnd: loc.verificationEndServerMs.map { fromMs($0, tickMs: bundle.tickMs) },
            stopRemoveOpen: loc.stopRemoveOpen,
            stopEndOpen: loc.stopEndOpen.compactMap(modelCardID),
            seen: loc.seenCardIDs.compactMap(modelCardID),
            seenBoot: Int(loc.seenBoot),
            goneBoot: loc.goneBoot.map { Int($0) },
            ending: loc.endingCardIDs.compactMap(modelCardID),
            startIntent: loc.startIntentCardID.flatMap(modelCardID),
            rulesHit: out.rulesHit
        )
    }

    static func runModelRecordIntent(
        _ w: World, phone p: Int, kind: Op.Kind, _ cfg: Config
    ) -> ComparableRemRecord {
        var copy = w
        copy.recordIntent(p, kind, cfg)
        let ph = copy.phones[p]
        return ComparableRemRecord(
            rem: ph.rem, remFire: ph.remFire, remRedacted: ph.remRedacted, verificationEnd: ph.verificationEnd
        )
    }

    static func runProductRecordIntent(
        _ bundle: ProductBundle, kind: Op.Kind, clockShift: Int
    ) -> ComparableRemRecord? {
        guard let op = mapOpKindForIntent(kind, bundle: bundle, clockShift: clockShift) else { return nil }
        var loc = bundle.main.local
        CountdownEffects.recordIntent(&loc, op: op, fold: bundle.main.fold)
        return ComparableRemRecord(
            rem: unmapRem(loc.rem, clockShift: clockShift, tickMs: bundle.tickMs),
            remFire: loc.remFireServerMs.map { fromMs($0, tickMs: bundle.tickMs) - clockShift } ?? 0,
            remRedacted: loc.remRedacted,
            verificationEnd: loc.verificationEndServerMs.map { fromMs($0, tickMs: bundle.tickMs) }
        )
    }

    static func runModelRecordResult(
        _ w: World, phone p: Int, result: World.CallResult, byOp: Bool, _ cfg: Config
    ) -> Rem {
        var copy = w
        copy.recordResult(p, result, byOp: byOp, cfg)
        return copy.phones[p].rem
    }

    static func runProductRecordResult(
        _ bundle: ProductBundle, result: CountdownCallResult, byOp: Bool, clockShift: Int
    ) -> Rem {
        var loc = bundle.main.local
        CountdownEffects.recordResult(&loc, result: result, byOp: byOp)
        return unmapRem(loc.rem, clockShift: clockShift, tickMs: bundle.tickMs)
    }

    // MARK: Private Conversion Helpers

    private static func mapCState(_ s: CState) -> CountdownFoldSnapshot.State {
        switch s {
        case .running: .running
        case .cancelled: .cancelled
        case .replaced: .replaced
        case .unsent: .unsent
        }
    }

    /// Assigns `effectiveAnswer` and `selectionAnswer` via contextual member lookup so
    /// `CountdownModelTests` does not need a direct `MessagesCore` dependency.
    private static func setFoldAnswers(_ fold: inout CountdownFoldSnapshot, effective: Ans, selection: Ans) {
        switch effective {
        case .inn: fold.effectiveAnswer = .going
        case .late: fold.effectiveAnswer = .late
        case .cant: fold.effectiveAnswer = .out
        case .none: fold.effectiveAnswer = nil
        }
        switch selection {
        case .inn: fold.selectionAnswer = .going
        case .late: fold.selectionAnswer = .late
        case .cant: fold.selectionAnswer = .out
        case .none: fold.selectionAnswer = nil
        }
    }

    private static func setRecordSelection(_ record: inout CountdownRecordContent, _ ans: Ans) {
        switch ans {
        case .inn: record.selection = .going
        case .late: record.selection = .late
        case .cant: record.selection = .out
        case .none: record.selection = nil
        }
    }

    private static func unmapRecordSelection(_ record: CountdownRecordContent) -> Ans {
        guard let sel = record.selection else { return .none }
        switch sel {
        case .going: return .inn
        case .late: return .late
        case .out: return .cant
        }
    }

    private static func mapWords(_ w: Words) -> CountdownWordsVisibility {
        switch w {
        case .generic: .generic
        case .full: .full
        case .redacted: .redacted
        }
    }

    private static func unmapWords(_ w: CountdownWordsVisibility) -> Words {
        switch w {
        case .generic: .generic
        case .full: .full
        case .redacted: .redacted
        }
    }

    private static func mapRem(_ rem: Rem, clockShift: Int, tickMs: UInt64) -> CountdownRemState {
        switch rem {
        case .none: .none
        case .arming(let fire): .arming(fireServerMs: toMs(fire + clockShift, tickMs: tickMs))
        case .armed: .armed
        case .removing(let decided): .removing(decidedConsumed: decided)
        case .consumed: .consumed
        }
    }

    private static func unmapRem(_ rem: CountdownRemState, clockShift: Int, tickMs: UInt64) -> Rem {
        switch rem {
        case .none: .none
        case .arming(let fireMs): .arming(fire: fromMs(fireMs, tickMs: tickMs) - clockShift)
        case .armed: .armed
        case .removing(let decided): .removing(decidedConsumed: decided)
        case .consumed: .consumed
        }
    }

    private static func mapRecord(
        _ r: Record, accountTag: String, key: String, startServerMs: UInt64, tickMs: UInt64
    ) -> CountdownRecordContent {
        let showWords = r.words == .full
        var out = CountdownRecordContent(
            rev: r.rev,
            accountTag: accountTag,
            key: key,
            conversationID: "conv",
            messageID: "msg",
            words: mapWords(r.words),
            label: showWords ? "L" : nil,
            senderName: showWords ? "S" : nil,
            startServerMs: startServerMs,
            selection: nil,
            buttons: r.buttons,
            serverMinusWallMs: toOffsetMs(r.offset, tickMs: tickMs),
            goingNames: [],
            isMine: false
        )
        setRecordSelection(&out, r.sel)
        return out
    }

    private static func mapDrawn(
        _ d: Drawn, accountTag: String, key: String, startServerMs: UInt64, tickMs: UInt64
    ) -> CountdownRecordContent? {
        guard d != .generic else { return nil }
        let showWords = d.words == .full
        var out = CountdownRecordContent(
            rev: d.rev,
            accountTag: accountTag,
            key: key,
            conversationID: "conv",
            messageID: "msg",
            words: mapWords(d.words),
            label: showWords ? "L" : nil,
            senderName: showWords ? "S" : nil,
            startServerMs: startServerMs,
            selection: nil,
            buttons: d.buttons,
            serverMinusWallMs: toOffsetMs(d.offset, tickMs: tickMs),
            goingNames: [],
            isMine: false
        )
        setRecordSelection(&out, d.sel)
        return out
    }

    private static func mapCard(
        _ c: Card, key: String, startServerMs: UInt64, tickMs: UInt64
    ) -> CountdownCardSnapshot {
        let tag: String? = switch c.a {
        case .r: accountTagR
        case .other: accountTagOther
        case .none: nil
        }
        return CountdownCardSnapshot(
            id: cardID(for: c.id),
            key: key,
            accountTag: tag,
            isPushed: c.pushed,
            content: CountdownCardContent(
                endServerMs: toMs(c.content.e, tickMs: tickMs),
                zero: c.content.z,
                stamp: toStamp(c.content.w, tickMs: tickMs)
            ),
            appliedStamp: toStamp(c.stamp, tickMs: tickMs),
            staleWallMs: toMs(c.staleWall, tickMs: tickMs),
            drawn: mapDrawn(c.drawn, accountTag: accountTagR, key: key, startServerMs: startServerMs, tickMs: tickMs),
            drawnWallMs: toMs(c.drawnWall, tickMs: tickMs),
            isStaleAtDraw: c.drawnWall >= c.staleWall
        )
    }

    private static func mapInFlight(_ ph: Phone) -> CountdownInFlightNotifications {
        var hasUnredacted = false
        scan: for call in ph.nCalls.reversed() {
            switch call {
            case .remove:
                break scan
            case .add(_, let redacted, _, _, _, _):
                if !redacted {
                    hasUnredacted = true
                    break scan
                }
            }
        }
        let lastIsRemoval: Bool
        if case .remove? = ph.nCalls.last { lastIsRemoval = true } else { lastIsRemoval = false }
        return CountdownInFlightNotifications(
            hasAddInFlight: ph.nCalls.contains(where: \.isAdd),
            hasUnredactedAddInFlight: hasUnredacted,
            hasRemovalInFlight: ph.removalInFlight,
            lastCallIsRemoval: lastIsRemoval
        )
    }

    private static func mapScope(_ s: Scope) -> CountdownScope {
        switch s {
        case .pass: .pass
        case .first: .first
        case .stop: .stop
        case .atOnce: .atOnce
        case .redraw: .redraw
        }
    }

    static func mapReach(_ r: Reach) -> CountdownReach {
        switch r {
        case .pending: .pending
        case .owned: .owned
        case .hide: .hide
        }
    }

    static func mapReadback(_ rb: Readback) -> CountdownReadback {
        switch rb {
        case .fired: .fired
        case .consumed: .consumed
        case .rang: .rang
        }
    }

    private static func unmapReadback(_ rb: CountdownReadback) -> Readback {
        switch rb {
        case .fired: .fired
        case .consumed: .consumed
        case .rang: .rang
        }
    }

    private static func unmapRemoval(_ r: CountdownRemoval) -> Removal {
        switch r {
        case .notSignedIn: .notSignedIn
        case .signOut: .signOut
        case .nseMark: .nseMark
        case .stopMark: .stopMark
        case .wantsEnded: .wantsEnded
        case .notHeld: .notHeld
        case .consumed: .consumed
        case .rang: .rang
        case .pastGrace: .pastGrace
        case .hiddenDue: .hiddenDue
        case .words: .words
        case .early: .early
        case .replace: .replace
        }
    }

    private static func unmapDesiredRequest(_ r: CountdownDesired.Request) -> Desired.Request {
        switch r {
        case .none(let why, let atOnce): .none(unmapRemoval(why), atOnce: atOnce)
        case .ring(let redacted, let late): .ring(redacted: redacted, late: late)
        case .unknown(let redacted): .unknown(redacted: redacted)
        }
    }

    private static func unmapAtOnce(_ a: CountdownAtOnce) -> AtOnce {
        AtOnce(why: unmapRemoval(a.why), request: a.request, row: a.row)
    }

    private static func mapOpKindForIntent(
        _ kind: Op.Kind, bundle: ProductBundle, clockShift: Int
    ) -> CountdownOpKind? {
        switch kind {
        case .remAdd(let fire, let redacted):
            let f = bundle.main.fold
            let fireMs = toMs(fire + clockShift, tickMs: bundle.tickMs)
            let payload = CountdownReminderPayload(
                id: CountdownEffects.reminderID(accountTag: accountTagR, key: mainKey),
                key: mainKey,
                accountTag: accountTagR,
                fireServerMs: fireMs,
                intervalSeconds: Double(bundle.tickMs) / 1_000.0,
                redacted: redacted,
                endServerMs: f?.endServerMs ?? epochMs,
                title: "T",
                subtitle: CountdownWords.now,
                body: redacted ? CountdownWords.countdown : "L",
                isMine: false,
                conversationID: "conv",
                thread: nil,
                senderAccountID: "s",
                seq: 1
            )
            return .remAdd(payload)
        case .remRemove(let rb, let stop, let delivered, _):
            return .remRemove(
                key: mainKey,
                id: CountdownEffects.reminderID(accountTag: accountTagR, key: mainKey),
                readback: mapReadback(rb),
                stop: stop,
                delivered: delivered,
                andThen: nil
            )
        default:
            return nil
        }
    }

    private static func normalizeModelWork(
        _ work: Work, _ w: World, phone p: Int, _ cfg: Config
    ) -> ComparableWork? {
        let ph = w.phones[p]
        let f = w.fold(p, cfg)
        switch work {
        case .now(let a):
            return .now(a)
        case .begin(let kind, let rule):
            switch kind {
            case .remAdd(let fire, let redacted):
                return .remAdd(fire: fire, redacted: redacted, rule: rule)
            case .remRemove(let rb, let stop, let delivered, let then):
                return .remRemove(
                    rb, stop: stop, delivered: delivered,
                    andThenFire: then?.fire, andThenRedacted: then?.redacted, rule: rule
                )
            case .rowRemove:
                return .rowRemove(rule: rule)
            case .cardEnd(let id, let stop):
                return .cardEnd(id: id, stop: stop, rule: rule)
            case .cardStart(_, let stampW):
                return .cardStart(w: stampW, rule: rule)
            case .redraw(let id, let content, let stamp, let staleWall, _):
                return .cardRedraw(
                    id: id, contentE: content.e, contentZ: content.z,
                    stamp: stamp, staleWall: staleWall, rule: rule
                )
            }
        case .writeRecord:
            let rec = w.computeRecord(p, cfg, rev: 0)
            return .writeRecord(ComparableRecordFields(
                words: rec.words, sel: rec.sel, buttons: rec.buttons, offset: rec.offset
            ))
        case .deleteRecord:
            return .deleteRecord
        case .update(let id):
            guard let c = ph.cards.first(where: { $0.id == id }) else { return nil }
            var content = c.content
            var rule = "13.4#4"
            if !c.pushed {
                let z = w.now(p).map { $0 >= f.end } ?? c.content.z
                if c.content.e != f.end || c.content.z != z { rule = "13.4#5" }
                content.e = f.end
                content.z = z
            }
            let stale = w.staleWallFor(p, content.e) ?? c.staleWall
            let stamp = c.pushed ? c.stamp : c.content.w
            return .cardRedraw(
                id: id, contentE: content.e, contentZ: content.z,
                stamp: stamp, staleWall: stale, rule: rule
            )
        case .reconcile, .signOutFinish, .drain, .promote, .leaveCut:
            return nil
        }
    }

    private static func unmapWork(
        _ work: CountdownWork, tickMs: UInt64, clockShift: Int
    ) -> ComparableWork {
        switch work {
        case .now(let a):
            return .now(unmapAtOnce(a))
        case .begin(let op, let rule):
            switch op {
            case .remAdd(let payload):
                return .remAdd(
                    fire: fromMs(payload.fireServerMs, tickMs: tickMs) - clockShift,
                    redacted: payload.redacted,
                    rule: rule
                )
            case .remRemove(_, _, let rb, let stop, let delivered, let andThen):
                return .remRemove(
                    unmapReadback(rb), stop: stop, delivered: delivered,
                    andThenFire: andThen.map { fromMs($0.fireServerMs, tickMs: tickMs) - clockShift },
                    andThenRedacted: andThen?.redacted,
                    rule: rule
                )
            case .rowRemove:
                return .rowRemove(rule: rule)
            case .cardEnd(_, let cardID, let stop):
                return .cardEnd(id: modelCardID(from: cardID) ?? -1, stop: stop, rule: rule)
            case .cardStart(_, _, _, let verificationStamp):
                return .cardStart(w: fromStamp(verificationStamp, tickMs: tickMs), rule: rule)
            case .cardRedraw(_, let cardID, let content, let stamp, let staleWallMs):
                return .cardRedraw(
                    id: modelCardID(from: cardID) ?? -1,
                    contentE: fromMs(content.endServerMs, tickMs: tickMs),
                    contentZ: content.zero,
                    stamp: fromStamp(stamp, tickMs: tickMs),
                    staleWall: fromMs(staleWallMs, tickMs: tickMs),
                    rule: rule
                )
            }
        case .writeRecord(_, let content):
            return .writeRecord(ComparableRecordFields(
                words: unmapWords(content.words),
                sel: unmapRecordSelection(content),
                buttons: content.buttons,
                offset: fromOffsetMs(content.serverMinusWallMs, tickMs: tickMs)
            ))
        case .deleteRecord:
            return .deleteRecord
        }
    }

    private static func endRulePriority(_ rule: String) -> Int {
        switch rule {
        case CountdownEffectsRule.cardWrongAccountOrStop: 0
        case CountdownEffectsRule.cardConversationLeft: 1
        case CountdownEffectsRule.cardUnmatchedEnded: 2
        case CountdownEffectsRule.cardLocalUnderPushed: 3
        case CountdownEffectsRule.cardSecondPushed: 4
        case CountdownEffectsRule.cardNotKept: 5
        case CountdownEffectsRule.cardUnverifiedEnded: 6
        default: 7
        }
    }

    private static func mergeEnds(
        main: [Desired.CardEnd], stray: [Desired.CardEnd], cardOrder: [Int]
    ) -> [Desired.CardEnd] {
        let combined = main + stray
        let sorted = combined.sorted { lhs, rhs in
            let lp = endRulePriority(lhs.rule)
            let rp = endRulePriority(rhs.rule)
            if lp != rp { return lp < rp }
            return (cardOrder.firstIndex(of: lhs.id) ?? Int.max) < (cardOrder.firstIndex(of: rhs.id) ?? Int.max)
        }
        var seen = Set<Int>()
        return sorted.filter { seen.insert($0.id).inserted }
    }

    private static func workTier(_ work: ComparableWork) -> Int {
        switch work {
        case .now:
            return 0
        case .remRemove(_, _, _, _, _, let rule) where rule == CountdownEffectsRule.signOutRemove:
            return 1
        case .cardEnd(_, _, let rule) where rule == CountdownEffectsRule.signOutEnd:
            return 2
        case .remRemove(_, _, _, _, _, let rule) where rule == CountdownEffectsRule.queueClosesStop:
            return 3
        case .cardEnd(_, _, let rule) where rule == CountdownEffectsRule.queueClosesStop:
            return 3
        case .rowRemove, .remAdd, .remRemove:
            return 4
        case .cardEnd(_, _, let rule):
            return 5 + endRulePriority(rule)
        case .writeRecord, .deleteRecord, .cardStart, .cardRedraw:
            return 20
        }
    }

    private static func pickHigherPriorityWork(
        main: ComparableWork, stray: ComparableWork, cardOrder: [Int]
    ) -> ComparableWork {
        let mt = workTier(main)
        let st = workTier(stray)
        if mt != st { return mt < st ? main : stray }
        if case .cardEnd(let mid, _, _) = main, case .cardEnd(let sid, _, _) = stray {
            return (cardOrder.firstIndex(of: mid) ?? Int.max) <= (cardOrder.firstIndex(of: sid) ?? Int.max) ? main : stray
        }
        return main
    }
}
