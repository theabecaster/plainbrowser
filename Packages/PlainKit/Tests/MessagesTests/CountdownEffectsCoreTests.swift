import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Pure unit tests for the L2 step-A countdown effects decision core (`CountdownEffects` and
/// `CountdownEffectsTypes`), pinning the executable model rules (`World.swift`, `Derived.swift`,
/// `Effects.swift`, `Reducer.swift`, `Rules.swift`), plan §13.3/§13.4/§13.6/§13.7, and the
/// 2026-12-13 lead rulings.
@Suite(.timeLimit(.minutes(1))) struct CountdownEffectsCoreTests {
    static let account = "acctA"
    static let nowMs: UInt64 = 10_000_000
    static let wallMs: UInt64 = 10_000_000
    static let cfg = CountdownEffectsConfig.default

    static func context(
        signedInAccountTag: String? = account, signOutOpenForAccountTag: String? = nil,
        serverNowMs: UInt64? = nowMs, wallNowMs: UInt64 = wallMs, bootSession: Int64 = 1,
        isForeground: Bool = true, unlocked: Bool = true, notifAuth: Bool = true, laAuth: Bool = true,
        showPreviewsAlways: Bool = true, startRefused: Bool = false,
        readLc: Int64 = 0, fullReadLc: Int64 = 0, nextLc: Int64 = 1,
        openConversationID: String? = nil
    ) -> CountdownPhoneContext {
        CountdownPhoneContext(
            signedInAccountTag: signedInAccountTag, signOutOpenForAccountTag: signOutOpenForAccountTag,
            serverNowMs: serverNowMs, wallNowMs: wallNowMs, bootSession: bootSession,
            isForeground: isForeground, unlocked: unlocked, notifAuth: notifAuth, laAuth: laAuth,
            showPreviewsAlways: showPreviewsAlways, startRefused: startRefused,
            readLc: readLc, fullReadLc: fullReadLc, nextLc: nextLc,
            openConversationID: openConversationID
        )
    }

    static func fold(
        key: String = "k1", conversationID: String = "c1", label: String = "I'm on",
        senderName: String = "Ana", isGroup: Bool = false, endServerMs: UInt64 = nowMs + 600_000,
        state: CountdownFoldSnapshot.State = .running, held: Bool = true, void: Bool = false,
        member: Bool = true, deleted: Bool = false, isMine: Bool = false, provisional: Bool = false,
        senderLeft: Bool = false, goingNames: [String] = ["Leo"],
        effectiveAnswer: CountdownAnswer? = .going, selectionAnswer: CountdownAnswer? = .going,
        isHidden: Bool = false, isMuted: Bool = false, senderBlocked: Bool = false,
        isSuppressed: Bool = false, historyIncomplete: Bool = false,
        orderState: CountdownOrderState? = nil
    ) -> CountdownFoldSnapshot {
        let resolvedOrder = orderState ?? CountdownOrderState.synthetic(
            held: held,
            state: state,
            endServerMs: endServerMs,
            answer: effectiveAnswer ?? selectionAnswer,
            suppressed: isSuppressed
        )
        return CountdownFoldSnapshot(
            key: key, conversationID: conversationID, messageID: "m-" + key, thread: "t1",
            title: isGroup ? "Game night" : senderName, senderName: senderName, senderAccountID: "s1",
            isGroup: isGroup, label: label, seq: 7, startServerMs: nowMs - 60_000, endServerMs: endServerMs,
            state: state, held: held, void: void, member: member, deleted: deleted, isMine: isMine,
            provisional: provisional, senderLeft: senderLeft, goingNames: goingNames,
            isHidden: isHidden, isMuted: isMuted, senderBlocked: senderBlocked,
            historyIncomplete: historyIncomplete, orderState: resolvedOrder
        )
    }

    static func card(
        id: String = "card-1", key: String = "k1", accountTag: String? = account, isPushed: Bool = false,
        endServerMs: UInt64 = nowMs + 600_000, zero: Bool = false, stamp: Int64 = 10_060,
        appliedStamp: Int64? = nil, staleWallMs: UInt64? = nowMs + 600_000, drawn: CountdownRecordContent? = nil
    ) -> CountdownCardSnapshot {
        CountdownCardSnapshot(
            id: id, key: key, accountTag: accountTag, isPushed: isPushed,
            content: CountdownCardContent(endServerMs: endServerMs, zero: zero, stamp: stamp),
            appliedStamp: appliedStamp ?? stamp, staleWallMs: staleWallMs, drawn: drawn
        )
    }

    static func request(
        key: String = "k1", accountTag: String? = account, id: String? = nil,
        fireWallMs: UInt64 = nowMs + 600_000, endServerMs: UInt64 = nowMs + 600_000,
        redacted: Bool = false, dueOpen: Bool = false,
        title: String = "Ana", subtitle: String = CountdownWords.now, body: String = "I'm on"
    ) -> CountdownRequestSnapshot {
        let resolvedID = id ?? (accountTag.map { CountdownEffects.reminderID(accountTag: $0, key: key) } ?? (CountdownEffects.reminderIDPrefix + key))
        return CountdownRequestSnapshot(
            id: resolvedID, key: key, accountTag: accountTag, fireWallMs: fireWallMs, endServerMs: endServerMs,
            redacted: redacted, dueOpen: dueOpen, title: title, subtitle: subtitle, body: body
        )
    }

    static func deliveredRow(
        key: String = "k1", accountTag: String? = account, id: String? = nil,
        words: CountdownWordsVisibility = .full, endServerMs: UInt64 = nowMs - 1_000, body: String = "I'm on"
    ) -> CountdownDeliveredRowSnapshot {
        let resolvedID = id ?? (accountTag.map { CountdownEffects.reminderID(accountTag: $0, key: key) } ?? (CountdownEffects.reminderIDPrefix + key))
        return CountdownDeliveredRowSnapshot(id: resolvedID, key: key, accountTag: accountTag, words: words, endServerMs: endServerMs, body: body)
    }

    // MARK: Removal Table (`Effects.swift` `Removal`)

    struct RemovalCase: Sendable, CustomStringConvertible {
        let removal: CountdownRemoval, readback: CountdownReadback, removesRow: Bool, rule: String, afterAddRule: String
        var description: String { "\(removal)" }

        static let all: [RemovalCase] = [
            .init(removal: .notSignedIn, readback: .fired, removesRow: false, rule: CountdownEffectsRule.signOutLateAddRemoved, afterAddRule: CountdownEffectsRule.wantsEndedAfterAdd),
            .init(removal: .signOut, readback: .fired, removesRow: true, rule: CountdownEffectsRule.signOutRemove, afterAddRule: CountdownEffectsRule.wantsEndedAfterAdd),
            .init(removal: .nseMark, readback: .consumed, removesRow: true, rule: CountdownEffectsRule.nseMarkRemoves, afterAddRule: CountdownEffectsRule.nseMarkAfterAdd),
            .init(removal: .stopMark, readback: .fired, removesRow: true, rule: CountdownEffectsRule.stopMarkRemoves, afterAddRule: CountdownEffectsRule.stopMarkAfterAdd),
            .init(removal: .wantsEnded, readback: .fired, removesRow: true, rule: CountdownEffectsRule.wantsEndedRemoved, afterAddRule: CountdownEffectsRule.wantsEndedAfterAdd),
            .init(removal: .notHeld, readback: .fired, removesRow: true, rule: CountdownEffectsRule.wantsEndedRemoved, afterAddRule: CountdownEffectsRule.wantsEndedAfterAdd),
            .init(removal: .consumed, readback: .consumed, removesRow: false, rule: CountdownEffectsRule.consumedPendingRemoved, afterAddRule: CountdownEffectsRule.rangDuringAdd),
            .init(removal: .rang, readback: .consumed, removesRow: false, rule: CountdownEffectsRule.rangDuringAdd, afterAddRule: CountdownEffectsRule.rangDuringAdd),
            .init(removal: .pastGrace, readback: .consumed, removesRow: true, rule: CountdownEffectsRule.pastGrace, afterAddRule: CountdownEffectsRule.wantsEndedAfterAdd),
            .init(removal: .hiddenDue, readback: .fired, removesRow: true, rule: CountdownEffectsRule.hiddenDueRemoved, afterAddRule: CountdownEffectsRule.wantsEndedAfterAdd),
            .init(removal: .words, readback: .fired, removesRow: false, rule: CountdownEffectsRule.hideAtOnce, afterAddRule: CountdownEffectsRule.wantsEndedAfterAdd),
            .init(removal: .early, readback: .rang, removesRow: false, rule: CountdownEffectsRule.obsoleteRemoved, afterAddRule: CountdownEffectsRule.endMovedAfterAdd),
            .init(removal: .replace, readback: .fired, removesRow: false, rule: CountdownEffectsRule.replace, afterAddRule: CountdownEffectsRule.wantsEndedAfterAdd),
        ]
    }

    /// Pins model `Effects.swift` `Removal` metadata across all 13 `CountdownRemoval` cases (§13.3 steps 1–4, §13.7).
    @Test(arguments: CountdownEffectsCoreTests.RemovalCase.all)
    func removalTableMatchesModel(_ c: RemovalCase) {
        #expect(c.removal.readback == c.readback)
        #expect(c.removal.removesRow == c.removesRow)
        #expect(c.removal.rule == c.rule)
        #expect(c.removal.afterAddRule == c.afterAddRule)
    }

    @Test func removalTableCoversAllCases() {
        #expect(RemovalCase.all.count == CountdownRemoval.allCases.count)
    }

    struct DesiredRemovalCase: Sendable, CustomStringConvertible {
        let name: String
        let input: CountdownKeyInput
        let ctx: CountdownPhoneContext
        let expected: CountdownRemoval
        let atOnce: Bool
        var description: String { name }

        private static let baseFold = CountdownEffectsCoreTests.fold()
        private static let baseCtx = CountdownEffectsCoreTests.context()

        static let priorityCases: [DesiredRemovalCase] = [
            .init(name: "notSignedIn", input: .init(key: "k1", fold: baseFold), ctx: CountdownEffectsCoreTests.context(signedInAccountTag: nil), expected: .notSignedIn, atOnce: false),
            .init(name: "nseMarkWinsOverStop", input: .init(key: "k1", fold: baseFold, local: .init(stopMark: true, nseMark: true)), ctx: baseCtx, expected: .nseMark, atOnce: true),
            .init(name: "stopMark", input: .init(key: "k1", fold: baseFold, local: .init(stopMark: true)), ctx: baseCtx, expected: .stopMark, atOnce: true),
            .init(name: "signOutOpen", input: .init(key: "k1", fold: baseFold), ctx: CountdownEffectsCoreTests.context(signedInAccountTag: CountdownEffectsCoreTests.account, signOutOpenForAccountTag: CountdownEffectsCoreTests.account), expected: .signOut, atOnce: true),
            .init(name: "wantsEnded", input: .init(key: "k1", fold: CountdownEffectsCoreTests.fold(state: .cancelled)), ctx: baseCtx, expected: .wantsEnded, atOnce: true),
            .init(name: "consumed", input: .init(key: "k1", fold: baseFold, local: .init(rem: .consumed)), ctx: baseCtx, expected: .consumed, atOnce: true),
            .init(name: "rang", input: .init(key: "k1", fold: baseFold, deliveredRow: CountdownEffectsCoreTests.deliveredRow(endServerMs: baseFold.endServerMs)), ctx: baseCtx, expected: .rang, atOnce: true),
            .init(name: "pastGrace", input: .init(key: "k1", fold: CountdownEffectsCoreTests.fold(endServerMs: CountdownEffectsCoreTests.nowMs - CountdownEffectsCoreTests.cfg.lateReminderGraceMs)), ctx: baseCtx, expected: .pastGrace, atOnce: false),
            .init(name: "notHeld", input: .init(key: "k1", fold: nil), ctx: baseCtx, expected: .notHeld, atOnce: false),
        ]

        static let pastGraceWithoutHeldGuardCases: [DesiredRemovalCase] = [
            .init(name: "unheldPastGrace", input: .init(key: "k1", fold: CountdownEffectsCoreTests.fold(endServerMs: CountdownEffectsCoreTests.nowMs - CountdownEffectsCoreTests.cfg.lateReminderGraceMs, held: false)), ctx: baseCtx, expected: .pastGrace, atOnce: false),
            .init(name: "unheldInGrace", input: .init(key: "k1", fold: CountdownEffectsCoreTests.fold(endServerMs: CountdownEffectsCoreTests.nowMs, held: false)), ctx: baseCtx, expected: .notHeld, atOnce: false),
            .init(name: "nilFold", input: .init(key: "k1", fold: nil), ctx: baseCtx, expected: .notHeld, atOnce: false),
        ]
    }

    /// Pins model `Effects.swift` `desired` removal priority order and `atOnce` classification (§13.3 steps 1–4, §13.9).
    @Test(arguments: CountdownEffectsCoreTests.DesiredRemovalCase.priorityCases)
    func desiredRemovalReasonsAndAtOnce(_ c: DesiredRemovalCase) {
        let got = CountdownEffects.desired(c.input, c.ctx, totalLiveCards: 0, Self.cfg)
        #expect(got.request == .none(c.expected, atOnce: c.atOnce))
    }

    // MARK: R5 Rules in the Core (`Effects.swift`, `Reducer.swift` R5 design (b))

    /// Pins R5 design (b): a stop ends every local card of the countdown first, before any other card work.
    @Test func r5StopEndsEveryLocalCardFirst() {
        let c1 = Self.card(id: "local-1", isPushed: false)
        let c2 = Self.card(id: "local-2", isPushed: false)
        let local = CountdownLocalState(stopMark: true, stopEndOpen: [c1.id, c2.id], verifiedCardIDs: [c1.id, c2.id])
        let input = CountdownKeyInput(key: "k1", fold: Self.fold(), local: local, liveCards: [c1, c2])
        let ctx = Self.context()

        let d = CountdownEffects.desired(input, ctx, totalLiveCards: 2, Self.cfg)
        #expect(d.ends == [
            CountdownDesired.CardEnd(id: c1.id, rule: CountdownEffectsRule.cardWrongAccountOrStop),
            CountdownDesired.CardEnd(id: c2.id, rule: CountdownEffectsRule.cardWrongAccountOrStop),
        ])
        #expect(d.start == false)

        // Stop scope closes stopEndOpen in order.
        let firstStop = CountdownEffects.effectWork(input, ctx, totalLiveCards: 2, Self.cfg, scope: .stop)
        #expect(firstStop == .begin(.cardEnd(key: "k1", cardID: c1.id, stop: true), rule: CountdownEffectsRule.queueClosesStop))

        let afterFirst = CountdownKeyInput(key: "k1", fold: Self.fold(), local: local, liveCards: [c2])
        let secondStop = CountdownEffects.effectWork(afterFirst, ctx, totalLiveCards: 1, Self.cfg, scope: .stop)
        #expect(secondStop == .begin(.cardEnd(key: "k1", cardID: c2.id, stop: true), rule: CountdownEffectsRule.queueClosesStop))
    }

    /// Pins R5 design (b) post-start check: a local card landing under a stop mark is immediately ended via `13.4#8a`.
    @Test func r5LocalCardLandingUnderStopCaughtByPostStartCheck() {
        let landed = Self.card(id: "late-local", isPushed: false)
        let local = CountdownLocalState(stopMark: true, verifiedCardIDs: [landed.id])
        let input = CountdownKeyInput(key: "k1", fold: Self.fold(), local: local, liveCards: [landed])
        let ctx = Self.context()

        let d = CountdownEffects.desired(input, ctx, totalLiveCards: 1, Self.cfg)
        let endsLandedUnderStop = d.ends.contains { $0.id == landed.id && $0.rule == CountdownEffectsRule.cardWrongAccountOrStop }
        #expect(endsLandedUnderStop)
        #expect(
            CountdownEffects.cardStep(input, d, ctx, Self.cfg)
                == .begin(.cardEnd(key: "k1", cardID: landed.id, stop: false), rule: CountdownEffectsRule.cardWrongAccountOrStop)
        )
    }

    /// Pins R5 owner-accepted bound: a pushed card arriving under a stop mark ends at the pass via
    /// `13.4#8a`, whether held or not yet held (before any qualifying drain).
    @Test(arguments: [true, false])
    func r5PushedCardUnderStopEndsAtPass(held: Bool) {
        let pushed = Self.card(id: "pushed-1", isPushed: true)
        let local = CountdownLocalState(stopMark: true, seenLcByCardID: [pushed.id: 5])
        let input = CountdownKeyInput(key: "k1", fold: held ? Self.fold() : nil, local: local, liveCards: [pushed])
        #expect(
            CountdownEffects.effectWork(input, Self.context(readLc: 4, fullReadLc: 4, nextLc: 5), totalLiveCards: 1, Self.cfg, scope: .pass)
                == .begin(.cardEnd(key: "k1", cardID: pushed.id, stop: false), rule: CountdownEffectsRule.cardWrongAccountOrStop)
        )
    }

    // MARK: Model L8 — No Pushed-Card Time "Conflict" End (Lead Ruling #1)

    /// Pins model L8 (lead ruling 2026-12-13 #1): Plain never ends a pushed card for a time mismatch
    /// with the fold and never rewrites a pushed card's `e` or `z` on redraw.
    @Test func pushedCardTimeMismatchNeverEndedOrRewritten() {
        let fold = Self.fold(endServerMs: Self.nowMs + 600_000)
        let pushed = Self.card(
            id: "pushed-1", isPushed: true, endServerMs: Self.nowMs + 1_200_000, zero: true,
            stamp: 42, appliedStamp: 42, staleWallMs: Self.wallMs + 1_200_000, drawn: nil
        )
        let ctx = Self.context()
        let record = CountdownEffects.computeRecord(fold, ctx, rev: 1)
        let input = CountdownKeyInput(key: "k1", fold: fold, liveCards: [pushed], record: record)

        let d = CountdownEffects.desired(input, ctx, totalLiveCards: 1, Self.cfg)
        #expect(d.ends.isEmpty)
        #expect(
            CountdownEffects.cardStep(input, d, ctx, Self.cfg)
                == .begin(
                    .cardRedraw(key: "k1", cardID: pushed.id, content: pushed.content, stamp: 42, staleWallMs: Self.wallMs + 1_200_000),
                    rule: CountdownEffectsRule.cardRedraw
                )
        )
    }

    // MARK: Multi-Countdown Budget & Room (`Rules.swift` reminder #4, card #9)

    /// Pins §13.3 step 3 (`13.3#4`): `reminderBudgetAllowedKeys` keeps at most 20 keys, prioritizing
    /// due requests first, then soonest `endServerMs` with ties by smaller `key`.
    @Test func reminderBudgetRankingAndEviction() {
        let ctx = Self.context()
        var inputs: [CountdownKeyInput] = []

        // 1 due request with a far-future fold end: must still rank first and survive.
        let dueKey = "z-due"
        let dueFold = Self.fold(key: dueKey, endServerMs: Self.nowMs + 9_000_000)
        let dueReq = Self.request(key: dueKey, fireWallMs: Self.wallMs + 1_000, endServerMs: dueFold.endServerMs)
        inputs.append(CountdownKeyInput(key: dueKey, fold: dueFold, local: CountdownLocalState(rem: .armed), pendingRequest: dueReq))

        // 18 unique soonest ends (+100s .. +117s).
        for i in 0..<18 {
            let key = String(format: "k-%02d", i)
            inputs.append(CountdownKeyInput(key: key, fold: Self.fold(key: key, endServerMs: Self.nowMs + UInt64((100 + i) * 1_000))))
        }

        // 3 tied at +200s: only smallest key ("tie-a") fits in the 20th slot; "tie-b" and "tie-c" lose.
        let tieEnd = Self.nowMs + 200_000
        let tieA = CountdownKeyInput(key: "tie-a", fold: Self.fold(key: "tie-a", endServerMs: tieEnd))
        let tieBReq = Self.request(key: "tie-b", fireWallMs: tieEnd, endServerMs: tieEnd)
        let tieB = CountdownKeyInput(key: "tie-b", fold: Self.fold(key: "tie-b", endServerMs: tieEnd), local: CountdownLocalState(rem: .armed), pendingRequest: tieBReq)
        let tieC = CountdownKeyInput(key: "tie-c", fold: Self.fold(key: "tie-c", endServerMs: tieEnd))
        inputs.append(contentsOf: [tieC, tieB, tieA])

        let allowed = CountdownEffects.reminderBudgetAllowedKeys(inputs, ctx, Self.cfg)
        #expect(allowed.count == CountdownChoices.reminderBudget)
        #expect(allowed.contains(dueKey) && allowed.contains("tie-a") && !allowed.contains("tie-b") && !allowed.contains("tie-c"))

        // Pending non-due request outside budget -> evicted with 13.3#4, readback .fired, row kept.
        let tieBDesired = CountdownEffects.desired(tieB, ctx, totalLiveCards: 0, Self.cfg, inReminderBudget: false)
        #expect(
            CountdownEffects.reminderStep(tieB, tieBDesired, ctx, Self.cfg, inReminderBudget: false)
                == .begin(.remRemove(key: "tie-b", id: tieBReq.id, readback: .fired, stop: false, delivered: false, andThen: nil), rule: CountdownEffectsRule.budgetEvicted)
        )

        // Unarmed candidate outside budget -> desired.add == false, reminderStep == nil.
        let tieCDesired = CountdownEffects.desired(tieC, ctx, totalLiveCards: 0, Self.cfg, inReminderBudget: false)
        #expect(tieCDesired.add == false)
        #expect(CountdownEffects.reminderStep(tieC, tieCDesired, ctx, Self.cfg, inReminderBudget: false) == nil)
    }

    struct CardRoomCase: Sendable, CustomStringConvertible {
        let name: String, inputs: [CountdownKeyInput], expectedKey: String?, expectedCardID: String?
        var description: String { name }

        private static func item(_ key: String, _ id: String, pushed: Bool = false, offsetMs: UInt64) -> CountdownKeyInput {
            let end = CountdownEffectsCoreTests.nowMs + offsetMs
            return CountdownKeyInput(
                key: key, fold: CountdownEffectsCoreTests.fold(key: key, endServerMs: end),
                liveCards: [CountdownEffectsCoreTests.card(id: id, key: key, isPushed: pushed, endServerMs: end)]
            )
        }

        static let all: [CardRoomCase] = [
            .init(name: "threeLocalEvictsLatest", inputs: [item("k1", "c1", offsetMs: 100_000), item("k2", "c2", offsetMs: 300_000), item("k3", "c3", offsetMs: 200_000)], expectedKey: "k2", expectedCardID: "c2"),
            .init(name: "tiedLocalEvictsGreaterKey", inputs: [item("a", "ca", offsetMs: 200_000), item("b", "cb", offsetMs: 200_000), item("c", "cc", offsetMs: 200_000)], expectedKey: "c", expectedCardID: "cc"),
            .init(name: "twoPushedOneLocalEvictsLocal", inputs: [item("p1", "cp1", pushed: true, offsetMs: 800_000), item("p2", "cp2", pushed: true, offsetMs: 900_000), item("k1", "c1", offsetMs: 100_000)], expectedKey: "k1", expectedCardID: "c1"),
            .init(name: "threePushedEvictsNone", inputs: [item("p1", "cp1", pushed: true, offsetMs: 800_000), item("p2", "cp2", pushed: true, offsetMs: 900_000), item("p3", "cp3", pushed: true, offsetMs: 950_000)], expectedKey: nil, expectedCardID: nil),
        ]
    }

    /// Pins §13.4 row 9 (`13.4#9`): room eviction ends local cards only (latest end, ties by greater key), never pushed cards.
    @Test(arguments: CountdownEffectsCoreTests.CardRoomCase.all)
    func cardRoomRankingAndPushedProtection(_ c: CardRoomCase) throws {
        let eviction = CountdownEffects.cardRoomEviction(c.inputs, Self.context(), Self.cfg)
        if let expectedKey = c.expectedKey, let expectedCardID = c.expectedCardID {
            let got = try #require(eviction)
            #expect(got.key == expectedKey && got.cardID == expectedCardID && got.rule == CountdownEffectsRule.cardRoomEvicted)
        } else {
            #expect(eviction == nil)
        }
    }

    /// Pins §13.6 `CardStartable` start order: soonest end first, ties by smaller key, capped at `maxActivities` (2).
    @Test func cardStartOrderRanking() {
        let inputs = [
            CountdownKeyInput(key: "b", fold: Self.fold(key: "b", endServerMs: Self.nowMs + 200_000)),
            CountdownKeyInput(key: "a", fold: Self.fold(key: "a", endServerMs: Self.nowMs + 200_000)),
            CountdownKeyInput(key: "c", fold: Self.fold(key: "c", endServerMs: Self.nowMs + 100_000)),
        ]
        #expect(CountdownEffects.cardStartOrder(inputs, Self.context(), Self.cfg) == ["c", "a"])
    }

    // MARK: G2 Unsampled Clock (Lead Ruling #4)

    /// Pins model G2 (lead ruling 2026-12-13 #4): before the first server sample this boot (`serverNowMs == nil`),
    /// nothing is armed or started and no boundary timer is scheduled.
    @Test func g2UnsampledClockBlocksAddOrStart() {
        let unsampled = Self.context(serverNowMs: nil)
        let empty = CountdownKeyInput(key: "k1", fold: Self.fold())
        let d = CountdownEffects.desired(empty, unsampled, totalLiveCards: 0, Self.cfg)
        #expect(d.request == .unknown(redacted: false))
        #expect(d.add == false && d.start == false)
        #expect(CountdownEffects.armable(empty, unsampled, Self.cfg) == false)
        #expect(CountdownEffects.cardStartable(empty, totalLiveCards: 0, unsampled, Self.cfg) == false)
        #expect(CountdownEffects.effectWork(empty, unsampled, totalLiveCards: 0, Self.cfg) == nil)
        #expect(CountdownEffects.nextBoundaryMs([empty], unsampled, Self.cfg) == nil)
    }

    struct UnsampledPendingCase: Sendable, CustomStringConvertible {
        let name: String, isHidden: Bool, reqRedacted: Bool, expectedRedacted: Bool, removesHiddenDue: Bool
        var description: String { name }

        static let all: [UnsampledPendingCase] = [
            .init(name: "visibleUnredactedStays", isHidden: false, reqRedacted: false, expectedRedacted: false, removesHiddenDue: false),
            .init(name: "hiddenUnredactedRemoved", isHidden: true, reqRedacted: false, expectedRedacted: true, removesHiddenDue: true),
            .init(name: "hiddenRedactedStays", isHidden: true, reqRedacted: true, expectedRedacted: true, removesHiddenDue: false),
        ]
    }

    /// Pins model G2 pending handling while unsampled: pending requests stay untouched except unredacted requests for hidden messages.
    @Test(arguments: CountdownEffectsCoreTests.UnsampledPendingCase.all)
    func g2UnsampledClockHoldsPendingExceptHiddenUnredacted(_ c: UnsampledPendingCase) {
        let unsampled = Self.context(serverNowMs: nil)
        let fold = Self.fold(isHidden: c.isHidden)
        let req = Self.request(fireWallMs: Self.wallMs + 50_000, endServerMs: fold.endServerMs, redacted: c.reqRedacted)
        let input = CountdownKeyInput(key: "k1", fold: fold, local: CountdownLocalState(rem: .armed), pendingRequest: req)
        let d = CountdownEffects.desired(input, unsampled, totalLiveCards: 0, Self.cfg)
        #expect(d.request == .unknown(redacted: c.expectedRedacted))
        let expectedWork: CountdownWork? = c.removesHiddenDue
            ? .begin(.remRemove(key: "k1", id: req.id, readback: .fired, stop: false, delivered: true, andThen: nil), rule: CountdownEffectsRule.hiddenDueRemoved)
            : nil
        #expect(CountdownEffects.reminderStep(input, d, unsampled, Self.cfg) == expectedWork)
    }

    // MARK: Per-Boot `goneBoot` (Lead Ruling #3, §13.4 Rows 11–12)

    /// Pins §13.4 rows 11–12 (lead ruling 2026-12-13 #3): a swiped card suppresses the countdown only during
    /// the same boot session (`goneBoot == bootSession`); Plain's own `ending` never sets `goneBoot`.
    @Test func goneBootIsScopedToCurrentBoot() {
        let boot1 = Self.context(bootSession: 100)
        let boot2 = Self.context(bootSession: 101)

        // Card seen in boot 100 disappears without Plain ending it -> goneBoot = 100, rule 13.4#11.
        let swipedLocal = CountdownLocalState(seenCardIDs: ["c1"], seenBoot: 100)
        let rec = CountdownEffects.reconciled(CountdownKeyInput(key: "k1", fold: Self.fold(), local: swipedLocal), boot1)
        #expect(rec.changed && rec.local.goneBoot == 100 && rec.rulesHit == [CountdownEffectsRule.cardGoneForBoot])

        // Same boot: suppressed.
        let inSameBoot = CountdownKeyInput(key: "k1", fold: Self.fold(), local: rec.local)
        #expect(CountdownEffects.gone(rec.local, boot1))
        #expect(CountdownEffects.cardKept(inSameBoot, pushed: false, boot1, Self.cfg) == false)
        #expect(CountdownEffects.cardStartable(inSameBoot, totalLiveCards: 0, boot1, Self.cfg) == false)

        // Next boot: no longer gone; reconciled resets seenBoot without re-marking gone.
        let afterReboot = CountdownEffects.reconciled(inSameBoot, boot2)
        #expect(afterReboot.local.seenBoot == 101 && afterReboot.local.goneBoot == 100)
        #expect(CountdownEffects.gone(afterReboot.local, boot2) == false)
        let rebootedInput = CountdownKeyInput(key: "k1", fold: Self.fold(), local: afterReboot.local)
        #expect(CountdownEffects.cardKept(rebootedInput, pushed: false, boot2, Self.cfg))
        #expect(CountdownEffects.cardStartable(rebootedInput, totalLiveCards: 0, boot2, Self.cfg))

        // Plain's own end (in endingCardIDs or stopEndOpen) disappearing is NEVER gone (G13).
        let ownEndLocal = CountdownLocalState(seenCardIDs: ["c1"], seenBoot: 100, endingCardIDs: ["c1"])
        let ownRec = CountdownEffects.reconciled(CountdownKeyInput(key: "k1", fold: Self.fold(), local: ownEndLocal), boot1)
        #expect(ownRec.local.goneBoot == nil && ownRec.local.seenCardIDs.isEmpty && ownRec.local.endingCardIDs.isEmpty && ownRec.rulesHit.isEmpty)
    }

    // MARK: Edited Delivered Row Rule Outside Model (Lead Ruling #2)

    struct EditedRowCase: Sendable, CustomStringConvertible {
        let name: String, isGroup: Bool, isHidden: Bool, label: String
        let words: CountdownWordsVisibility, body: String, expectedRule: String?
        var description: String { name }

        static let all: [EditedRowCase] = [
            .init(name: "unedited1to1", isGroup: false, isHidden: false, label: "I'm on", words: .full, body: "I'm on", expectedRule: nil),
            .init(name: "edited1to1", isGroup: false, isHidden: false, label: "I'm in", words: .full, body: "I'm on", expectedRule: CountdownEffectsRule.editDeliveredRowGoes),
            .init(name: "uneditedGroup", isGroup: true, isHidden: false, label: "I'm in", words: .full, body: "Ana: I'm in", expectedRule: nil),
            .init(name: "editedGroup", isGroup: true, isHidden: false, label: "I'm in", words: .full, body: "Ana: I'm on", expectedRule: CountdownEffectsRule.editDeliveredRowGoes),
            .init(name: "hiddenTakesModelRule", isGroup: false, isHidden: true, label: "I'm in", words: .full, body: "I'm on", expectedRule: CountdownEffectsRule.rowRemoved),
            .init(name: "redactedUnaffected", isGroup: false, isHidden: false, label: "I'm in", words: .redacted, body: CountdownWords.countdown, expectedRule: nil),
        ]
    }

    /// Pins `edit.deliveredRowGoes` (lead ruling 2026-12-13 #2): edited full rows are removed; unedited,
    /// hidden (model `13.3.rowRemoved`), and redacted rows keep their exact model behavior.
    @Test(arguments: CountdownEffectsCoreTests.EditedRowCase.all)
    func editedDeliveredRowUsesExplicitEditRule(_ c: EditedRowCase) {
        let ctx = Self.context(), endedAt = Self.nowMs - 1_000
        let fold = Self.fold(label: c.label, senderName: "Ana", isGroup: c.isGroup, endServerMs: endedAt, isHidden: c.isHidden)
        let row = Self.deliveredRow(words: c.words, endServerMs: endedAt, body: c.body)
        let input = CountdownKeyInput(key: "k1", fold: fold, deliveredRow: row)
        let d = CountdownEffects.desired(input, ctx, totalLiveCards: 0, Self.cfg)
        #expect(d.rowGoesRule == c.expectedRule)
        if let rule = c.expectedRule {
            #expect(CountdownEffects.reminderStep(input, d, ctx, Self.cfg) == .begin(.rowRemove(key: "k1", id: row.id), rule: rule))
        }
    }

    // MARK: Reminder ID Helpers (Lead Ruling #6)

    struct ReminderIDParseCase: Sendable, CustomStringConvertible {
        let raw: String, expected: ParsedCountdownReminderID?, expectedLegacy: Bool?
        var description: String { raw.isEmpty ? "<empty>" : raw }

        static let all: [ReminderIDParseCase] = [
            .init(raw: "countdown.acct_1-A.key_9-Z", expected: .init(accountTag: "acct_1-A", key: "key_9-Z"), expectedLegacy: false),
            .init(raw: "countdown.key_9-Z", expected: .init(accountTag: nil, key: "key_9-Z"), expectedLegacy: true),
            .init(raw: "", expected: nil, expectedLegacy: nil),
            .init(raw: "countdown", expected: nil, expectedLegacy: nil),
            .init(raw: "countdown.", expected: nil, expectedLegacy: nil),
            .init(raw: "countdown..k1", expected: nil, expectedLegacy: nil),
            .init(raw: "countdown.acct.", expected: nil, expectedLegacy: nil),
            .init(raw: "countdown.a.b.c", expected: nil, expectedLegacy: nil),
            .init(raw: "other.acct.k1", expected: nil, expectedLegacy: nil),
        ]
    }

    /// Pins §13.3 reminder ID parsing (lead ruling 2026-12-13 #6) for 3-part, legacy 2-part, and malformed IDs.
    @Test(arguments: CountdownEffectsCoreTests.ReminderIDParseCase.all)
    func parseReminderIDCases(_ c: ReminderIDParseCase) {
        let parsed = CountdownEffects.parseReminderID(c.raw)
        #expect(parsed == c.expected)
        if let expectedLegacy = c.expectedLegacy { #expect(parsed?.isLegacy == expectedLegacy) }
    }

    /// Pins reminder ID formatting and legacy 2-part reminder cleanup at launch and sign-out.
    @Test func reminderIDBuildAndLegacyCleanup() {
        #expect(CountdownEffects.reminderID(accountTag: "acct_1-A", key: "key_9-Z") == "countdown.acct_1-A.key_9-Z")

        let legacyReq = Self.request(key: "k1", accountTag: nil, id: "countdown.k1")
        let legacyInput = CountdownKeyInput(key: "k1", fold: Self.fold(), local: CountdownLocalState(rem: .armed), pendingRequest: legacyReq)
        let ctx = Self.context()
        #expect(CountdownEffects.reconciled(legacyInput, ctx).local.rem == .armed)
        let dLaunch = CountdownEffects.desired(legacyInput, ctx, totalLiveCards: 0, Self.cfg)
        #expect(dLaunch.request == .none(.notSignedIn, atOnce: false))
        #expect(
            CountdownEffects.reminderStep(legacyInput, dLaunch, ctx, Self.cfg)
                == .begin(.remRemove(key: "k1", id: "countdown.k1", readback: .fired, stop: false, delivered: false, andThen: nil), rule: CountdownEffectsRule.signOutLateAddRemoved)
        )

        let signOutCtx = Self.context(signedInAccountTag: nil, signOutOpenForAccountTag: Self.account)
        #expect(
            CountdownEffects.effectWork(legacyInput, signOutCtx, totalLiveCards: 0, Self.cfg, scope: .first)
                == .begin(.remRemove(key: "k1", id: "countdown.k1", readback: .fired, stop: false, delivered: true, andThen: nil), rule: CountdownEffectsRule.signOutRemove)
        )
    }

    // MARK: Three Writers of `rem`, At-Once Removals, Late Grace & Card Rules

    /// Pins model G8 & G13: monotonic `.consumed`, final-fact-first reconcile, early +5 removal,
    /// Hide reaching in-flight unredacted adds, and late-grace replace vs `pastGrace`.
    @Test func threeWritersAtOnceAndLateGrace() {
        let ctx = Self.context(), f = Self.fold()
        var local = CountdownLocalState()

        // Intent -> armed -> vanished -> consumed (13.3#5) -> stays consumed forever.
        let addPayload = CountdownReminderPayload(
            id: CountdownEffects.reminderID(accountTag: Self.account, key: "k1"),
            key: "k1", accountTag: Self.account, fireServerMs: f.endServerMs, intervalSeconds: 600,
            redacted: false, endServerMs: f.endServerMs, title: f.title, subtitle: CountdownWords.now,
            body: f.label, isMine: false, conversationID: f.conversationID, thread: f.thread,
            senderAccountID: f.senderAccountID, seq: f.seq
        )
        CountdownEffects.recordIntent(&local, op: .remAdd(addPayload), fold: f)
        #expect(local.rem == .arming(fireServerMs: f.endServerMs) && local.verificationEndServerMs == f.endServerMs)

        CountdownEffects.recordResult(&local, result: .added(pending: true, failed: false, fired: false), byOp: true)
        #expect(local.rem == .armed)

        // Pending still present while .removing -> final fact wins (.armed).
        CountdownEffects.recordIntent(&local, op: .remRemove(key: "k1", id: addPayload.id, readback: .consumed, stop: false, delivered: false, andThen: nil), fold: f)
        #expect(local.rem == .removing(decidedConsumed: true))
        let stillPending = CountdownEffects.reconciled(CountdownKeyInput(key: "k1", fold: f, local: local, pendingRequest: Self.request()), ctx)
        #expect(stillPending.local.rem == .armed)

        // Armed and gone -> consumed with 13.3#5; later recordResult/recordIntent never leaves .consumed.
        let goneRec = CountdownEffects.reconciled(CountdownKeyInput(key: "k1", fold: f, local: stillPending.local), ctx)
        #expect(goneRec.local.rem == .consumed && goneRec.rulesHit == [CountdownEffectsRule.consumedReadback])
        var consumedLocal = goneRec.local
        CountdownEffects.recordIntent(&consumedLocal, op: .remRemove(key: "k1", id: addPayload.id, readback: .fired, stop: false, delivered: false, andThen: nil), fold: f)
        CountdownEffects.recordResult(&consumedLocal, result: .removed(.fired, fired: false, rang: false), byOp: true)
        #expect(consumedLocal.rem == .consumed)

        // Stored +5 made request early -> owedAtOnce returns .early even inside the due window.
        let earlyReq = Self.request(fireWallMs: Self.wallMs + 1_000, endServerMs: Self.nowMs + 1_000, dueOpen: true)
        let earlyInput = CountdownKeyInput(key: "k1", fold: Self.fold(endServerMs: Self.nowMs + 300_000), local: CountdownLocalState(rem: .armed), pendingRequest: earlyReq)
        #expect(CountdownEffects.owedAtOnce(earlyInput, ctx, Self.cfg, reach: .pending) == CountdownAtOnce(key: "k1", why: .early, request: true, row: false))

        // Hide with .hide reach takes an in-flight unredacted add even with no pending request yet.
        let hideInput = CountdownKeyInput(key: "k1", fold: Self.fold(isHidden: true), inFlightNotifications: CountdownInFlightNotifications(hasAddInFlight: true, hasUnredactedAddInFlight: true))
        #expect(CountdownEffects.owedAtOnce(hideInput, ctx, Self.cfg, reach: .hide) == CountdownAtOnce(key: "k1", why: .words, request: true, row: false))

        // Late grace: replace at now + 2 s when room remains; pastGrace when now + 2 s reaches end + grace.
        let lateFold = Self.fold(endServerMs: Self.nowMs - 10_000)
        let lateInput = CountdownKeyInput(key: "k1", fold: lateFold, local: CountdownLocalState(rem: .armed), pendingRequest: Self.request(fireWallMs: Self.wallMs + 20_000, endServerMs: lateFold.endServerMs))
        let dLate = CountdownEffects.desired(lateInput, ctx, totalLiveCards: 0, Self.cfg)
        #expect(dLate.request == .ring(redacted: false, late: true))
        if case .begin(.remRemove(_, _, .fired, false, false, let next?), rule: let rule)? = CountdownEffects.reminderStep(lateInput, dLate, ctx, Self.cfg) {
            #expect(rule == CountdownEffectsRule.graceReplace && next.fireServerMs == Self.nowMs + Self.cfg.dueWindowMs)
        } else {
            Issue.record("expected graceReplace")
        }

        let nearGraceEndFold = Self.fold(endServerMs: Self.nowMs - (Self.cfg.lateReminderGraceMs - 1_000))
        let nearGraceReq = Self.request(fireWallMs: Self.wallMs + 500, endServerMs: nearGraceEndFold.endServerMs)
        let nearGraceInput = CountdownKeyInput(key: "k1", fold: nearGraceEndFold, local: CountdownLocalState(rem: .armed), pendingRequest: nearGraceReq)
        let dNearGrace = CountdownEffects.desired(nearGraceInput, ctx, totalLiveCards: 0, Self.cfg)
        #expect(
            CountdownEffects.reminderStep(nearGraceInput, dNearGrace, ctx, Self.cfg)
                == .begin(.remRemove(key: "k1", id: nearGraceReq.id, readback: .consumed, stop: false, delivered: true, andThen: nil), rule: CountdownEffectsRule.pastGrace)
        )
    }

    /// Pins §13.4 step 3 card end order (`13.4#8end`, `13.4#3`, `13.4#14`, `13.4.unverifiedEnded`)
    /// and `SenderPhone` rules (provisional card without reminder, `senderLeft` permanently disabling effects).
    @Test func cardEndOrderAndSenderSpecialization() {
        let ctx = Self.context(readLc: 2, fullReadLc: 2, nextLc: 3)

        // Row 8: unmatched pushed card kept while fullReadLc < seenLc, ended once fullReadLc >= seenLc.
        let stray = Self.card(id: "stray", isPushed: true)
        let strayInput = CountdownKeyInput(key: "k1", fold: nil, local: CountdownLocalState(seenLcByCardID: [stray.id: 3]), liveCards: [stray])
        #expect(CountdownEffects.desired(strayInput, ctx, totalLiveCards: 1, Self.cfg).ends.isEmpty)
        #expect(
            CountdownEffects.desired(strayInput, Self.context(readLc: 3, fullReadLc: 3, nextLc: 4), totalLiveCards: 1, Self.cfg).ends
                == [CountdownDesired.CardEnd(id: stray.id, rule: CountdownEffectsRule.cardUnmatchedEnded)]
        )

        // Row 3 (local under pushed) & Row 14 (second pushed by card id order).
        let pFirst = Self.card(id: "p-z", isPushed: true), pSecond = Self.card(id: "p-a", isPushed: true), localCard = Self.card(id: "l-1", isPushed: false)
        let dupLocal = CountdownLocalState(seenCardIDs: [pFirst.id, pSecond.id], verifiedCardIDs: [localCard.id])
        let dDup = CountdownEffects.desired(CountdownKeyInput(key: "k1", fold: Self.fold(), local: dupLocal, liveCards: [pFirst, pSecond, localCard]), ctx, totalLiveCards: 3, Self.cfg)
        #expect(dDup.ends == [
            CountdownDesired.CardEnd(id: localCard.id, rule: CountdownEffectsRule.cardLocalUnderPushed),
            CountdownDesired.CardEnd(id: pFirst.id, rule: CountdownEffectsRule.cardSecondPushed),
        ])

        // Unverified local card ended (§13.4 Stamps).
        let dUnverified = CountdownEffects.desired(CountdownKeyInput(key: "k1", fold: Self.fold(), liveCards: [localCard]), ctx, totalLiveCards: 1, Self.cfg)
        #expect(dUnverified.ends == [CountdownDesired.CardEnd(id: localCard.id, rule: CountdownEffectsRule.cardUnverifiedEnded)])

        // Sender provisional countdown: card starts, reminder never arms, record has no answer buttons.
        let provFold = Self.fold(isMine: true, provisional: true, effectiveAnswer: nil, selectionAnswer: nil)
        let dProv = CountdownEffects.desired(CountdownKeyInput(key: "k1", fold: provFold), ctx, totalLiveCards: 0, Self.cfg)
        #expect(dProv.add == false && dProv.start == true)
        #expect(CountdownEffects.computeRecord(provFold, ctx, rev: 1).buttons == false)

        // Sender who left: permanently loses wants and cardKept (P16, R40).
        let leftFold = Self.fold(isMine: true, senderLeft: true, effectiveAnswer: nil, selectionAnswer: nil)
        #expect(CountdownEffects.wants(leftFold, CountdownLocalState(), ctx) == false)
        #expect(CountdownEffects.cardKept(CountdownKeyInput(key: "k1", fold: leftFold), pushed: false, ctx, Self.cfg) == false)
    }

    /// Pins Step A fix (a) (`Effects.swift` lines 203–208): rows 3 and 14 sort cards by card id
    /// (`local.first`, `pushed[1]`), never by first-seen order.
    @Test func rows3And14UseModelCardIDOrder() {
        let ctx = Self.context()
        let pZ = Self.card(id: "p-z", isPushed: true), pA = Self.card(id: "p-a", isPushed: true)
        let lB = Self.card(id: "l-b", isPushed: false), lA = Self.card(id: "l-a", isPushed: false)

        // Seen order puts p-z before p-a and l-b before l-a; model order keeps p-a and ends l-a + p-z.
        let local = CountdownLocalState(seenCardIDs: [pZ.id, pA.id, lB.id, lA.id], verifiedCardIDs: [lB.id, lA.id])
        let d = CountdownEffects.desired(CountdownKeyInput(key: "k1", fold: Self.fold(), local: local, liveCards: [pZ, lB, pA, lA]), ctx, totalLiveCards: 4, Self.cfg)
        #expect(d.ends == [
            CountdownDesired.CardEnd(id: lA.id, rule: CountdownEffectsRule.cardLocalUnderPushed),
            CountdownDesired.CardEnd(id: pZ.id, rule: CountdownEffectsRule.cardSecondPushed),
        ])

        // Three pushed cards: only pushed[1] by id ("p-b") is emitted this step (model `pushed[1]`).
        let pC = Self.card(id: "p-c", isPushed: true), pB = Self.card(id: "p-b", isPushed: true)
        let dThree = CountdownEffects.desired(CountdownKeyInput(key: "k1", fold: Self.fold(), liveCards: [pC, pB, pA]), ctx, totalLiveCards: 3, Self.cfg)
        #expect(dThree.ends == [CountdownDesired.CardEnd(id: pB.id, rule: CountdownEffectsRule.cardSecondPushed)])
    }

    /// Pins Step A fix (b) (`Effects.swift` lines 169–170): `n >= end + grace` (`pastGrace`) is
    /// checked before `!w` (`notHeld`) with no extra `held` guard.
    @Test(arguments: CountdownEffectsCoreTests.DesiredRemovalCase.pastGraceWithoutHeldGuardCases)
    func pastGraceCheckedBeforeNotHeldWithoutHeldGuard(_ c: DesiredRemovalCase) {
        let got = CountdownEffects.desired(c.input, c.ctx, totalLiveCards: 0, Self.cfg)
        #expect(got.request == .none(c.expected, atOnce: c.atOnce))
    }

    /// Pins differential finding #1 (`Effects.swift` lines 329–335): inside the late grace, a
    /// pending request whose stale `fireView` is already at or past `end + grace` is STILL replaced
    /// via `13.3.graceReplace` (never prematurely consumed as `13.3.pastGrace`) as long as
    /// `now + lateGraceStepMs < end + grace`, and stays eligible in `reminderBudgetAllowedKeys`.
    @Test func lateGraceReplacesWhenFireViewPastGraceButRoomRemains() {
        let ctx = Self.context()
        let lateFold = Self.fold(endServerMs: Self.nowMs - 10_000)
        // graceEnd = nowMs + 50_000; fireView = nowMs + 80_000 >= graceEnd, yet nowMs + 2_000 < graceEnd.
        let req = Self.request(fireWallMs: Self.wallMs + 80_000, endServerMs: lateFold.endServerMs)
        let input = CountdownKeyInput(key: "k1", fold: lateFold, local: CountdownLocalState(rem: .armed), pendingRequest: req)
        let d = CountdownEffects.desired(input, ctx, totalLiveCards: 0, Self.cfg)
        #expect(d.request == .ring(redacted: false, late: true))
        if case .begin(.remRemove(_, _, .fired, false, false, let next?), rule: let rule)? = CountdownEffects.reminderStep(input, d, ctx, Self.cfg) {
            #expect(rule == CountdownEffectsRule.graceReplace && next.fireServerMs == Self.nowMs + Self.cfg.lateGraceStepMs)
        } else {
            Issue.record("expected graceReplace when n + lateGraceStepMs < end + grace")
        }
        #expect(CountdownEffects.reminderBudgetAllowedKeys([input], ctx, Self.cfg).contains("k1"))
    }

    /// Pins differential finding #2: `lateGraceStepMs` independently sets the late-grace next step
    /// and `pastGrace` cutoff even when `dueWindowMs` is 0 (exact whole-tick tolerance).
    @Test func lateGraceStepIsIndependentOfDueWindowTolerance() {
        let exactCfg = CountdownEffectsConfig(
            settleAfterMs: 3_000, lateReminderGraceMs: 2_000, minLeadReminderMs: 1_000, minLeadCardMs: 1_000,
            dueWindowMs: 0, lateGraceStepMs: 1_000
        )
        let ctx = Self.context()
        // end = now - 1_000, graceEnd = now + 1_000: n + lateGraceStepMs (1_000) >= graceEnd -> pastGrace.
        let atCutoffFold = Self.fold(endServerMs: Self.nowMs - 1_000)
        let req = Self.request(fireWallMs: Self.wallMs + 2_000, endServerMs: atCutoffFold.endServerMs)
        let atCutoff = CountdownKeyInput(key: "k1", fold: atCutoffFold, local: CountdownLocalState(rem: .armed), pendingRequest: req)
        let dCutoff = CountdownEffects.desired(atCutoff, ctx, totalLiveCards: 0, exactCfg)
        #expect(
            CountdownEffects.reminderStep(atCutoff, dCutoff, ctx, exactCfg)
                == .begin(.remRemove(key: "k1", id: req.id, readback: .consumed, stop: false, delivered: true, andThen: nil), rule: CountdownEffectsRule.pastGrace)
        )

        // end = now, graceEnd = now + 2_000: n + 1_000 < graceEnd -> graceReplace at now + 1_000.
        let withRoomFold = Self.fold(endServerMs: Self.nowMs)
        let withRoom = CountdownKeyInput(key: "k1", fold: withRoomFold, local: CountdownLocalState(rem: .armed), pendingRequest: req)
        let dRoom = CountdownEffects.desired(withRoom, ctx, totalLiveCards: 0, exactCfg)
        if case .begin(.remRemove(_, _, .fired, false, false, let next?), rule: let rule)? = CountdownEffects.reminderStep(withRoom, dRoom, ctx, exactCfg) {
            #expect(rule == CountdownEffectsRule.graceReplace && next.fireServerMs == Self.nowMs + 1_000)
        } else {
            Issue.record("expected graceReplace at now + lateGraceStepMs")
        }
    }

    /// Pins §13.4 row `8left` (lead ruling 2026-12-13): any card (pushed or local, held or unheld)
    /// for a conversation the signed-in account has left ends at the first pass with rule
    /// `13.4#8left`, winning over row 8 keep-until-read / `13.4#8end` and row 7 `13.4#7`, while
    /// row `8a` (wrong account or stop mark) still wins over `13.4#8left`.
    @Test func conversationLeftEndsCardsAtOnce() {
        let ctx = Self.context(readLc: 2, fullReadLc: 2, nextLc: 3)
        let unsampledCtx = Self.context(serverNowMs: nil, readLc: 2, fullReadLc: 2, nextLc: 3)
        let pushed = Self.card(id: "p-1", isPushed: true)
        let local = Self.card(id: "l-1", isPushed: false)
        let localState = CountdownLocalState(seenLcByCardID: [pushed.id: 3], verifiedCardIDs: [local.id])
        let expectedEnds = [
            CountdownDesired.CardEnd(id: pushed.id, rule: CountdownEffectsRule.cardConversationLeft),
            CountdownDesired.CardEnd(id: local.id, rule: CountdownEffectsRule.cardConversationLeft),
        ]

        // 1. Held recipient (`member == false`), pushed & local -> `13.4#8left` (wins over row 7 & row 3).
        let heldRecipient = CountdownKeyInput(
            key: "k1", fold: Self.fold(held: true, member: false), local: localState, liveCards: [pushed, local]
        )
        let dHeldRecipient = CountdownEffects.desired(heldRecipient, ctx, totalLiveCards: 2, Self.cfg)
        #expect(dHeldRecipient.ends == expectedEnds && dHeldRecipient.start == false)

        // 2. Held sender (`isMine && senderLeft`), pushed & local -> `13.4#8left`.
        let heldSender = CountdownKeyInput(
            key: "k1", fold: Self.fold(held: true, isMine: true, senderLeft: true, effectiveAnswer: nil, selectionAnswer: nil),
            local: localState, liveCards: [pushed, local]
        )
        #expect(CountdownEffects.desired(heldSender, ctx, totalLiveCards: 2, Self.cfg).ends == expectedEnds)

        // 3. Unheld (`fold == nil`, `conversationLeft == true`), pushed & local -> `13.4#8left`
        //    with no wait for a drain (even unsampled) and winning over `13.4#8end` after a drain.
        let unheldNilFold = CountdownKeyInput(
            key: "k1", fold: nil, local: localState, liveCards: [pushed, local], conversationLeft: true
        )
        #expect(CountdownEffects.desired(unheldNilFold, ctx, totalLiveCards: 2, Self.cfg).ends == expectedEnds)
        #expect(CountdownEffects.desired(unheldNilFold, unsampledCtx, totalLiveCards: 2, Self.cfg).ends == expectedEnds)
        #expect(CountdownEffects.desired(unheldNilFold, Self.context(readLc: 3, fullReadLc: 3, nextLc: 4), totalLiveCards: 2, Self.cfg).ends == expectedEnds)

        // 4. Unheld folds (`held == false`) with `!member` or `isMine && senderLeft` -> `13.4#8left`.
        let unheldRecipient = CountdownKeyInput(
            key: "k1", fold: Self.fold(held: false, member: false), local: localState, liveCards: [pushed, local]
        )
        let unheldSender = CountdownKeyInput(
            key: "k1", fold: Self.fold(held: false, isMine: true, senderLeft: true, effectiveAnswer: nil, selectionAnswer: nil),
            local: localState, liveCards: [pushed, local]
        )
        #expect(CountdownEffects.desired(unheldRecipient, ctx, totalLiveCards: 2, Self.cfg).ends == expectedEnds)
        #expect(CountdownEffects.desired(unheldSender, ctx, totalLiveCards: 2, Self.cfg).ends == expectedEnds)

        // 5. Row 8a (wrong account or stop mark) still takes precedence over `13.4#8left`.
        let foreign = Self.card(id: "p-foreign", accountTag: "acctB", isPushed: true)
        let withForeign = CountdownKeyInput(
            key: "k1", fold: nil, local: localState, liveCards: [foreign, pushed], conversationLeft: true
        )
        #expect(
            CountdownEffects.desired(withForeign, ctx, totalLiveCards: 2, Self.cfg).ends == [
                CountdownDesired.CardEnd(id: foreign.id, rule: CountdownEffectsRule.cardWrongAccountOrStop),
                CountdownDesired.CardEnd(id: pushed.id, rule: CountdownEffectsRule.cardConversationLeft),
            ]
        )
        let withStop = CountdownKeyInput(
            key: "k1", fold: nil, local: CountdownLocalState(stopMark: true, seenLcByCardID: [pushed.id: 3]),
            liveCards: [pushed], conversationLeft: true
        )
        #expect(
            CountdownEffects.desired(withStop, ctx, totalLiveCards: 1, Self.cfg).ends
                == [CountdownDesired.CardEnd(id: pushed.id, rule: CountdownEffectsRule.cardWrongAccountOrStop)]
        )
    }

    /// L2 r1 #8 / L3b step 2: Row 8 records `nextLc` at first sighting (`seenLc`) and qualifies an
    /// unmatched pushed card only when a full queue read reaching at least `seenLc` completes
    /// (`fullReadLc >= seenLc`). A read already in progress when the card appeared (`nextLc == 2`,
    /// `fullReadLc == 0 -> 1`) does not qualify; a read started after sighting (`fullReadLc == 2`) does.
    @Test func row8DrainStartGenerationVsCompletedGeneration() {
        let pushed = Self.card(id: "push-in-flight", isPushed: true)
        let inProgressCtx = CountdownPhoneContext(
            signedInAccountTag: Self.account, signOutOpenForAccountTag: nil,
            serverNowMs: Self.nowMs, wallNowMs: Self.wallMs, bootSession: 1,
            isForeground: true, unlocked: true, notifAuth: true, laAuth: true,
            showPreviewsAlways: true, startRefused: false,
            readLc: 0, fullReadLc: 0, nextLc: 2, openConversationID: nil
        )
        let rec = CountdownEffects.reconciled(CountdownKeyInput(key: "k1", fold: nil, liveCards: [pushed]), inProgressCtx)
        #expect(rec.local.seenLcByCardID[pushed.id] == 2)

        // When the in-progress read finishes at fullReadLc == 1 < seenLc (2) -> NOT qualified.
        let afterInFlightDrainCtx = CountdownPhoneContext(
            signedInAccountTag: Self.account, signOutOpenForAccountTag: nil,
            serverNowMs: Self.nowMs, wallNowMs: Self.wallMs, bootSession: 1,
            isForeground: true, unlocked: true, notifAuth: true, laAuth: true,
            showPreviewsAlways: true, startRefused: false,
            readLc: 1, fullReadLc: 1, nextLc: 2, openConversationID: nil
        )
        let input = CountdownKeyInput(key: "k1", fold: nil, local: rec.local, liveCards: [pushed])
        #expect(CountdownEffects.desired(input, afterInFlightDrainCtx, totalLiveCards: 1, Self.cfg).ends.isEmpty)

        // A new read starting after sighting and completing at fullReadLc == 2 >= seenLc -> QUALIFIES.
        let afterNewDrainCtx = CountdownPhoneContext(
            signedInAccountTag: Self.account, signOutOpenForAccountTag: nil,
            serverNowMs: Self.nowMs, wallNowMs: Self.wallMs, bootSession: 1,
            isForeground: true, unlocked: true, notifAuth: true, laAuth: true,
            showPreviewsAlways: true, startRefused: false,
            readLc: 2, fullReadLc: 2, nextLc: 3, openConversationID: nil
        )
        #expect(
            CountdownEffects.desired(input, afterNewDrainCtx, totalLiveCards: 1, Self.cfg).ends
                == [CountdownDesired.CardEnd(id: pushed.id, rule: CountdownEffectsRule.cardUnmatchedEnded)]
        )
    }

    /// L2 r1 F2: a foreign account's leftover live card on the same key must never enter the
    /// signed-in account's `seenCardIDs` / `seenLcByCardID` or poison `goneBoot` if it vanishes.
    @Test func reconciledIgnoresForeignAccountCardsOnSameKey() {
        let foreignCard = Self.card(id: "card-acctA", key: "k1", accountTag: "acctA", isPushed: true)
        let ctxB = Self.context(signedInAccountTag: "acctB", signOutOpenForAccountTag: "acctA")
        let foldB = Self.fold(key: "k1", label: "AcctB fold")
        let foreignRecord = CountdownEffects.computeRecord(
            Self.fold(key: "k1", label: "AcctA secret"),
            Self.context(signedInAccountTag: "acctA"),
            rev: 1
        )
        let inputWithForeign = CountdownKeyInput(
            key: "k1",
            fold: foldB,
            local: CountdownLocalState(seenBoot: ctxB.bootSession),
            liveCards: [foreignCard],
            record: foreignRecord
        )

        let rec1 = CountdownEffects.reconciled(inputWithForeign, ctxB)
        #expect(rec1.local.seenCardIDs.isEmpty)
        #expect(rec1.local.seenLcByCardID.isEmpty)
        #expect(rec1.local.goneBoot == nil)
        #expect(CountdownEffects.recordMatches(inputWithForeign, ctxB) == false)

        // Even after the foreign card disappears without acctB ending it, acctB's goneBoot stays nil.
        let inputAfterVanish = CountdownKeyInput(
            key: "k1", fold: foldB, local: rec1.local, liveCards: [], record: nil
        )
        let rec2 = CountdownEffects.reconciled(inputAfterVanish, ctxB)
        #expect(rec2.local.goneBoot == nil)
        #expect(rec2.rulesHit.isEmpty)
    }

    /// L2 r2 part G follow-up 2 & 3: deleted conversations (fold gone) and blocked senders
    /// (unheld) end pushed cards immediately via `13.4#7` without waiting for a queue drain
    /// (`Derived.answerable`: `!f.deleted && !blocked`). Other unheld pushed cards — even if an
    /// own App Group record exists on the key — still wait for a qualifying drain (`13.4#8`), and
    /// foreign App Group records delete immediately (`Properties.swift:245-250` `signedOutClean`,
    /// G12) even when an own unmatched pushed card is present.
    @Test func deletedAndBlockedUnheldPushedCardsEndViaRow7WithoutDrain() {
        let ctx = Self.context(readLc: 2, fullReadLc: 2, nextLc: 3)
        let afterDrainCtx = Self.context(readLc: 3, fullReadLc: 3, nextLc: 4)
        let pushed = Self.card(id: "p-1", isPushed: true)
        let local = CountdownLocalState(seenLcByCardID: [pushed.id: 3])

        // 1. Deleted conversation (fold gone): ends via 13.4#7 with NO drain wait (and beats 13.4#8end).
        // Lead ruling A — matches the executable model's observable outcome:
        // - `Model/Reducer.swift:467-481` stores `.deleteThrough` on `.member(.deleteConversation, p)`
        //   without clearing `stored & 1` and removes reminders at once via `removeFirst`.
        // - `Model/World.swift:450, 470` (`foldEvents`) therefore keeps `f.held = true` with
        //   `f.deleted = true` (also documented in `ProductMapping.swift:22-23`), while SQLite's
        //   `clearConversation` deletes the `message`/`countdown` rows and reports `deletedKeys`.
        // - `Model/Derived.swift:148-156, 177-181` makes `answerable`, `eligible`, `wants`, and
        //   `cardKept` false, so `Model/Effects.swift:218-222` (row 7, `if f.held, !mine.isEmpty`)
        //   ends the pushed card immediately with `13.4#7` without waiting for a queue read (row 8
        //   at `Model/Effects.swift:208-210` does not apply because `f.held == true`), and
        //   `Model/Effects.swift:166, 189` removes reminders and delivered rows.
        let deletedInput = CountdownKeyInput(
            key: "k1", fold: nil, local: local, liveCards: [pushed], conversationDeleted: true
        )
        let deletedStop = CountdownEffects.isFoldGoneStop(deletedInput)
        #expect(deletedStop == true)
        let deletedBeforeDrain = CountdownEffects.desired(deletedInput, ctx, totalLiveCards: 1, Self.cfg).ends
        #expect(deletedBeforeDrain == [CountdownDesired.CardEnd(id: pushed.id, rule: CountdownEffectsRule.cardNotKept)])
        let deletedAfterDrain = CountdownEffects.desired(deletedInput, afterDrainCtx, totalLiveCards: 1, Self.cfg).ends
        #expect(deletedAfterDrain == [CountdownDesired.CardEnd(id: pushed.id, rule: CountdownEffectsRule.cardNotKept)])

        // 2. Blocked sender (fold gone): ends via 13.4#7 with NO drain wait.
        // Lead ruling A — matches the executable model's observable outcome:
        // - `Model/Reducer.swift:713-718, 874-911` records `.block` in `stored`, sets
        //   `phones[p].blocked = true` (line 907) without clearing `stored & 1`, and removes
        //   reminders at once via `removeFirst`.
        // - `Model/World.swift:450, 474` (`foldEvents`) keeps `f.held = true` for a countdown this
        //   phone held; in production `EngineCountdownFacts.swift:605-658` populates `blockedKeys`
        //   only from known/held rows (`countdown`/`countdown_known`/`countdown_event`), never for
        //   never-seen unmatched pushed cards (which still wait for row 8, case 4 below).
        // - `Model/Derived.swift:148-156, 177-181` makes `answerable`, `eligible`, `wants`, and
        //   `cardKept` false, so `Model/Effects.swift:218-222` (row 7) ends the pushed card
        //   immediately with `13.4#7` without waiting for a queue read, `Model/Effects.swift:166, 189`
        //   removes reminders and delivered rows, and `Model/Properties.swift:266-270`
        //   (`blockReachesEveryPhone`) asserts no card, reminder, or delivered row remains.
        let blockedInput = CountdownKeyInput(
            key: "k1", fold: nil, local: local, liveCards: [pushed], senderBlocked: true
        )
        let blockedStop = CountdownEffects.isFoldGoneStop(blockedInput)
        #expect(blockedStop == true)
        let blockedEnds = CountdownEffects.desired(blockedInput, ctx, totalLiveCards: 1, Self.cfg).ends
        #expect(blockedEnds == [CountdownDesired.CardEnd(id: pushed.id, rule: CountdownEffectsRule.cardNotKept)])

        // 3. Unheld key with an own App Group record (neither deleted nor blocked) is NOT a Row 7
        //    stop in the model: it waits for a qualifying drain and then ends via Row 8 (`13.4#8end`).
        let ownRecord = CountdownEffects.computeRecord(Self.fold(key: "k1"), ctx, rev: 1)
        let ownRecordInput = CountdownKeyInput(
            key: "k1", fold: nil, local: local, liveCards: [pushed], record: ownRecord
        )
        let ownRecordStop = CountdownEffects.isFoldGoneStop(ownRecordInput)
        #expect(ownRecordStop == false)
        let ownRecordBeforeDrain = CountdownEffects.desired(ownRecordInput, ctx, totalLiveCards: 1, Self.cfg)
        #expect(ownRecordBeforeDrain.ends.isEmpty)
        let ownRecordAfterDrain = CountdownEffects.desired(ownRecordInput, afterDrainCtx, totalLiveCards: 1, Self.cfg).ends
        #expect(ownRecordAfterDrain == [CountdownDesired.CardEnd(id: pushed.id, rule: CountdownEffectsRule.cardUnmatchedEnded)])

        // 4. Never-seen unmatched pushed card (no fold, no record, not deleted/blocked/left) STILL waits for drain.
        let neverSeen = CountdownKeyInput(key: "k1", fold: nil, local: local, liveCards: [pushed])
        let neverSeenStop = CountdownEffects.isFoldGoneStop(neverSeen)
        #expect(neverSeenStop == false)
        let neverSeenBeforeDrain = CountdownEffects.desired(neverSeen, ctx, totalLiveCards: 1, Self.cfg).ends
        #expect(neverSeenBeforeDrain.isEmpty)
        let neverSeenAfterDrain = CountdownEffects.desired(neverSeen, afterDrainCtx, totalLiveCards: 1, Self.cfg).ends
        #expect(neverSeenAfterDrain == [CountdownDesired.CardEnd(id: pushed.id, rule: CountdownEffectsRule.cardUnmatchedEnded)])

        // 5. Foreign App Group record alongside an own unmatched pushed card is deleted without waiting
        //    for the card to end (`Properties.swift:245-250` `signedOutClean`, G12).
        let foreignRecord = CountdownEffects.computeRecord(
            Self.fold(key: "k1", label: "Foreign secret"), Self.context(signedInAccountTag: "acctB"), rev: 1
        )
        let withForeignRecord = CountdownKeyInput(
            key: "k1", fold: nil, local: local, liveCards: [pushed], record: foreignRecord
        )
        let foreignStop = CountdownEffects.isFoldGoneStop(withForeignRecord)
        #expect(foreignStop == false)
        let dForeign = CountdownEffects.desired(withForeignRecord, ctx, totalLiveCards: 1, Self.cfg)
        #expect(dForeign.ends.isEmpty && dForeign.needRecord == false)
        let foreignStep = CountdownEffects.cardStep(withForeignRecord, dForeign, ctx, Self.cfg)
        #expect(foreignStep == .deleteRecord(key: "k1"))
    }

    // MARK: L3b Step 2 — Pure Local-Order Derivation Pins (`CountdownOrder`)

    /// Pins `Derived.swift:84-87, 102-109` (`CountdownOrder.latestAction` & `effective`):
    /// a `.droppedLate` action whose sampled moment was strictly before `fold.endServerMs` stands
    /// as the effective answer (including when the fold has an earlier or same-timestamp answer, or
    /// a later answer from this same device), unless another phone authored a counted answer in the
    /// fold with `atServerMs > moment`. An unsampled or post-end `.droppedLate` action does not stand.
    @Test func droppedLateActionStandsBeforeEndUnlessOtherPhoneAnsweredLater() {
        let endMs = Self.nowMs + 600_000
        let tapMoment = Self.nowMs + 100_000
        let lateAction = CountdownActionRecord(
            lc: 4,
            key: "k1",
            clientID: "cid-late",
            value: .going,
            momentServerMs: tapMoment,
            sentState: .dropped
        )

        // 1. Fold has no own answer -> droppedLate before end stands.
        let emptyFold = CountdownOrderFold(held: true, state: .running, endServerMs: endMs)
        let effEmpty = CountdownOrder.effective(actions: [lateAction], fold: emptyFold)
        #expect(effEmpty.answer == .going)
        #expect(effEmpty.source == .action(lc: 4))

        // 2. Other phone answered at or before `tapMoment` -> droppedLate STILL stands.
        let earlierOtherFold = CountdownOrderFold(
            held: true, state: .running, endServerMs: endMs,
            ownAnswer: .init(answer: .out, seq: 12, atServerMs: tapMoment, fromThisDevice: false, lc: nil)
        )
        let effEarlierOther = CountdownOrder.effective(actions: [lateAction], fold: earlierOtherFold)
        #expect(effEarlierOther.answer == .going)
        #expect(effEarlierOther.source == .action(lc: 4))

        // 3. Same device has a fold answer with `atServerMs > tapMoment` -> still stands (only OTHER phone overrides).
        let laterSelfFold = CountdownOrderFold(
            held: true, state: .running, endServerMs: endMs,
            ownAnswer: .init(answer: .out, seq: 13, atServerMs: tapMoment + 5_000, fromThisDevice: true, lc: 2)
        )
        let effLaterSelf = CountdownOrder.effective(actions: [lateAction], fold: laterSelfFold)
        #expect(effLaterSelf.answer == .going)
        #expect(effLaterSelf.source == .action(lc: 4))

        // 4. Other phone answered strictly after `tapMoment` -> other phone's fold answer wins.
        let laterOtherFold = CountdownOrderFold(
            held: true, state: .running, endServerMs: endMs,
            ownAnswer: .init(answer: .out, seq: 14, atServerMs: tapMoment + 1, fromThisDevice: false, lc: nil)
        )
        let effLaterOther = CountdownOrder.effective(actions: [lateAction], fold: laterOtherFold)
        #expect(effLaterOther.answer == .out)
        #expect(effLaterOther.source == .fold(seq: 14, fromThisDevice: false, lc: nil))

        // 5. Unsampled (`momentServerMs == nil`) or at/after end (`moment >= end`) `.droppedLate` is skipped by `latestAction`.
        let unsampledDrop = CountdownActionRecord(
            lc: 5, key: "k1", clientID: "cid-unsampled", value: .late, momentServerMs: nil, sentState: .dropped
        )
        let atEndDrop = CountdownActionRecord(
            lc: 6, key: "k1", clientID: "cid-atend", value: .late, momentServerMs: endMs, sentState: .dropped
        )
        let latestSkipped = CountdownOrder.latestAction(actions: [unsampledDrop, atEndDrop], fold: emptyFold)
        #expect(latestSkipped == nil)
        let effSkipped = CountdownOrder.effective(actions: [unsampledDrop, atEndDrop], fold: earlierOtherFold)
        #expect(effSkipped.answer == .out)
        #expect(effSkipped.source == .fold(seq: 12, fromThisDevice: false, lc: nil))
    }

    /// Pins `Derived.swift:83` (`CountdownOrder.latestAction` & `effective`):
    /// a `postEnd` plain reaction (`value == .none`, `postEnd == true`) that is still `.pending`
    /// is skipped by `latestAction`, so it never hides a prior answer in the fold (or a prior
    /// standing action). Once its self-copy is counted in the fold, the fold's `.none` (at `.fold(seq)`)
    /// takes effect.
    @Test func postEndPlainReactionPendingDoesNotHideAnswer() {
        let endMs = Self.nowMs + 600_000
        let priorFold = CountdownOrderFold(
            held: true,
            state: .running,
            endServerMs: endMs,
            ownAnswer: .init(answer: .going, seq: 10, atServerMs: Self.nowMs, fromThisDevice: true, lc: 1)
        )
        let pendingPostEnd = CountdownActionRecord(
            lc: 2,
            key: "k1",
            clientID: "cid-postend",
            value: .none,
            momentServerMs: endMs + 1_000,
            sentState: .queued,
            postEnd: true
        )

        // While queued or sent without self-copy (still .pending), postEnd plain reaction is NOT L.
        let latestWhileQueued = CountdownOrder.latestAction(actions: [pendingPostEnd], fold: priorFold)
        #expect(latestWhileQueued == nil)
        let effWhileQueued = CountdownOrder.effective(actions: [pendingPostEnd], fold: priorFold)
        #expect(effWhileQueued.answer == .going)
        #expect(effWhileQueued.source == .fold(seq: 10, fromThisDevice: true, lc: 1))

        // Same when HTTP 200 arrived (`.sent(seq)`) before the self-copy lands in the fold.
        var sentPostEnd = pendingPostEnd
        sentPostEnd.sentState = .sent(seq: 20)
        let outcomeSent = CountdownOrder.outcome(action: sentPostEnd, fold: priorFold)
        #expect(outcomeSent == .pending)
        let effWhileSent = CountdownOrder.effective(actions: [sentPostEnd], fold: priorFold)
        #expect(effWhileSent.answer == .going)
        #expect(effWhileSent.source == .fold(seq: 10, fromThisDevice: true, lc: 1))

        // Through `CountdownEffects`, the fold snapshot with `orderState` keeps `.going` on the card record.
        let orderState = CountdownOrderState(journal: [], actions: [sentPostEnd], cutLc: nil, fold: priorFold)
        let snap = Self.fold(
            endServerMs: endMs,
            effectiveAnswer: nil,
            selectionAnswer: nil,
            orderState: orderState
        )
        let record = CountdownEffects.computeRecord(snap, Self.context(), rev: 1)
        #expect(record.selection == .going)

        // If a +5 extended `endServerMs` so the postEnd plain reaction WAS counted in the fold, the fold clears the answer.
        let countedPostEndFold = CountdownOrderFold(
            held: true,
            state: .running,
            endServerMs: endMs + 300_000,
            storedOwnEventClientIDs: ["cid-postend"],
            countedOwnEventClientIDs: ["cid-postend"],
            storedEventSeqs: [20],
            countedEventSeqs: [20],
            ownAnswer: .init(answer: .none, seq: 20, atServerMs: endMs + 1_000, fromThisDevice: true, lc: 2)
        )
        let outcomeLanded = CountdownOrder.outcome(action: sentPostEnd, fold: countedPostEndFold)
        #expect(outcomeLanded == .landed)
        let effAfterCount = CountdownOrder.effective(actions: [sentPostEnd], fold: countedPostEndFold)
        #expect(effAfterCount.answer == .none)
        #expect(effAfterCount.source == .fold(seq: 20, fromThisDevice: true, lc: 2))
    }

    /// Pins `Derived.swift:115-137` (`CountdownOrder.lifted`, `selection`) and `CountdownEffects`
    /// integration: a cut at `cutLc = 5` suppresses a prior fold In (`lc = 2`), is lifted by a
    /// newer pending In from this phone (`lc = 6`), and is re-held (suppressed again) if that
    /// newer In is `.refused`.
    @Test func cutLiftedByNewerOwnInAndReheldWhenRefused() {
        let endMs = Self.nowMs + 600_000
        let foldWithOldIn = CountdownOrderFold(
            held: true,
            state: .running,
            endServerMs: endMs,
            ownAnswer: .init(answer: .going, seq: 10, atServerMs: Self.nowMs - 10_000, fromThisDevice: true, lc: 2)
        )
        let cutLc: Int64 = 5

        // 1. Before any newer In: cut holds (old In at lc 2 <= cutLc 5 does not lift).
        let liftedBefore = CountdownOrder.lifted(cutLc: cutLc, actions: [], fold: foldWithOldIn)
        #expect(liftedBefore == false)
        let selBefore = CountdownOrder.selection(
            key: "k1", journal: [], actions: [], cutLc: cutLc, fold: foldWithOldIn, serverNowMs: Self.nowMs
        )
        #expect(selBefore.answer == .none)
        #expect(selBefore.source == .none)

        // 2. Newer In from this phone (`lc = 6 > cutLc = 5`) lifts the cut and restores eligibility & selection.
        let newerIn = CountdownActionRecord(
            lc: 6,
            key: "k1",
            clientID: "cid-lift",
            value: .going,
            momentServerMs: Self.nowMs,
            sentState: .queued
        )
        let liftedByNewIn = CountdownOrder.lifted(cutLc: cutLc, actions: [newerIn], fold: foldWithOldIn)
        #expect(liftedByNewIn == true)
        let selLifted = CountdownOrder.selection(
            key: "k1", journal: [], actions: [newerIn], cutLc: cutLc, fold: foldWithOldIn, serverNowMs: Self.nowMs
        )
        #expect(selLifted.answer == .going)
        #expect(selLifted.source == .action(lc: 6))

        let liftedSnap = Self.fold(
            endServerMs: endMs,
            effectiveAnswer: nil,
            selectionAnswer: nil,
            isSuppressed: false,
            orderState: CountdownOrderState(journal: [], actions: [newerIn], cutLc: cutLc, fold: foldWithOldIn)
        )
        let eligibleLifted = CountdownEffects.eligible(liftedSnap, Self.context())
        #expect(eligibleLifted == true)
        let wantsLifted = CountdownEffects.wants(liftedSnap, CountdownLocalState(), Self.context())
        #expect(wantsLifted == true)
        let recordLifted = CountdownEffects.computeRecord(liftedSnap, Self.context(), rev: 1)
        #expect(recordLifted.selection == .going)

        // 3. Newer In is refused -> effective falls back to old fold In (`lc = 2 <= cutLc = 5`) -> cut re-holds!
        var refusedIn = newerIn
        refusedIn.sentState = .refused
        let liftedAfterRefuse = CountdownOrder.lifted(cutLc: cutLc, actions: [refusedIn], fold: foldWithOldIn)
        #expect(liftedAfterRefuse == false)
        let selAfterRefuse = CountdownOrder.selection(
            key: "k1", journal: [], actions: [refusedIn], cutLc: cutLc, fold: foldWithOldIn, serverNowMs: Self.nowMs
        )
        #expect(selAfterRefuse.answer == .none)
        #expect(selAfterRefuse.source == .none)

        let reheldSnap = Self.fold(
            endServerMs: endMs,
            effectiveAnswer: nil,
            selectionAnswer: nil,
            isSuppressed: false,
            orderState: CountdownOrderState(journal: [], actions: [refusedIn], cutLc: cutLc, fold: foldWithOldIn)
        )
        let eligibleReheld = CountdownEffects.eligible(reheldSnap, Self.context())
        #expect(eligibleReheld == false)
        let wantsReheld = CountdownEffects.wants(reheldSnap, CountdownLocalState(), Self.context())
        #expect(wantsReheld == false)
        let recordReheld = CountdownEffects.computeRecord(reheldSnap, Self.context(), rev: 2)
        #expect(recordReheld.selection == nil)
    }

    /// Pins lead ruling Q3 & `Derived.swift:55-76` (`CountdownOrder.outcome`) plus
    /// `MessagesCore.CountdownTimeline.fold(..., ownAccount:)`:
    /// HTTP 200 (`.sent(seq)`) alone leaves an action `.pending`; it becomes `.landed` ONLY when
    /// its own self-copy is stored and counted in the fold (or `.droppedLate` / `.ignored` if
    /// stored but not counted by the fold).
    @Test func outcomeStaysPendingAfterSendUntilSelfCopyCounted() {
        let sender = ID16(hi: 1, lo: 1)
        let me = ID16(hi: 2, lo: 2)
        let myClientID = ID16(hi: 3, lo: 3)
        let startMs = Self.nowMs - 60_000
        let origin = CountdownTimeline.Origin(seq: 1, at: startMs, durationS: 600, sender: sender)
        let endMs = startMs + 600_000

        let sentAction = CountdownActionRecord(
            lc: 3,
            key: "k1",
            clientID: myClientID.uuidString,
            value: .going,
            momentServerMs: Self.nowMs,
            sentState: .sent(seq: 15)
        )

        // 1. HTTP 200 received (`.sent(15)`), self-copy NOT yet stored in fold -> `.pending` (never `.landed`).
        let emptyTimeline = CountdownTimeline.fold(origin, events: [], ownAccount: me)
        let foldBeforeSelfCopy = CountdownOrderFold(held: true, timeline: emptyTimeline, actions: [sentAction])
        let outcomeBefore = CountdownOrder.outcome(action: sentAction, fold: foldBeforeSelfCopy)
        #expect(outcomeBefore == .pending)
        let effBefore = CountdownOrder.effective(actions: [sentAction], fold: foldBeforeSelfCopy)
        #expect(effBefore.answer == .going)
        #expect(effBefore.source == .action(lc: 3))

        // 2. Self-copy stored locally with `at >= end` so fold did NOT count it -> `.droppedLate` (or `.ignored` if `postEnd`).
        let lateEvent = CountdownTimeline.Event(
            seq: 15, at: endMs + 1_000, account: me, kind: .reaction(.going), clientID: myClientID, fromThisDevice: true
        )
        let uncountedTimeline = CountdownTimeline.fold(origin, events: [lateEvent], ownAccount: me)
        #expect(uncountedTimeline.countedClientIDs.isEmpty)
        #expect(uncountedTimeline.ownAnswerMeta == nil)
        let foldUncounted = CountdownOrderFold(
            held: true,
            timeline: uncountedTimeline,
            actions: [sentAction],
            storedOwnEventClientIDs: [myClientID.uuidString],
            storedEventSeqs: [15]
        )
        let outcomeUncounted = CountdownOrder.outcome(action: sentAction, fold: foldUncounted)
        #expect(outcomeUncounted == .droppedLate)

        var postEndSent = sentAction
        postEndSent.value = .none
        postEndSent.postEnd = true
        let outcomePostEndUncounted = CountdownOrder.outcome(action: postEndSent, fold: foldUncounted)
        #expect(outcomePostEndUncounted == .ignored)

        // 3. Self-copy stored locally with `at < end` so fold counts it -> `.landed`, and `effective` provenance moves to `.fold`.
        let onTimeEvent = CountdownTimeline.Event(
            seq: 15, at: Self.nowMs + 500, account: me, kind: .reaction(.going), clientID: myClientID, fromThisDevice: true
        )
        let countedTimeline = CountdownTimeline.fold(origin, events: [onTimeEvent], ownAccount: me)
        let hasClientID = countedTimeline.countedClientIDs.contains(myClientID)
        #expect(hasClientID == true)
        #expect(countedTimeline.ownAnswerMeta?.answer == .going)
        #expect(countedTimeline.ownAnswerMeta?.seq == 15)
        #expect(countedTimeline.ownAnswerMeta?.fromThisDevice == true)

        let foldCounted = CountdownOrderFold(
            held: true,
            timeline: countedTimeline,
            actions: [sentAction],
            storedOwnEventClientIDs: [myClientID.uuidString],
            storedEventSeqs: [15],
            countedEventSeqs: [15]
        )
        let outcomeCounted = CountdownOrder.outcome(action: sentAction, fold: foldCounted)
        #expect(outcomeCounted == .landed)
        let effCounted = CountdownOrder.effective(actions: [sentAction], fold: foldCounted)
        #expect(effCounted.answer == .going)
        #expect(effCounted.source == .fold(seq: 15, fromThisDevice: true, lc: 3))
    }

    /// Pins `Reducer.swift:775, 1510-1539`: `CountdownOrder.drainDecision` marks
    /// `rowAnsweredNothing` only when a signed-in, non-lost row tap settles `.ignored` AND an own
    /// delivered row is still present (never when the row was already removed, e.g. by a later stop).
    @Test func drainDecisionMarksRowAnsweredNothingOnlyWithDeliveredRow() {
        let endMs = Self.nowMs
        let fold = CountdownOrderFold(held: true, state: .running, endServerMs: endMs)
        let lateRowTap = CountdownJournalEntry(
            lc: 3,
            kind: .tap(CountdownJournalTap(
                key: "k1", answer: .going, momentServerMs: endMs, fromRow: true, unread: false
            )),
            lost: false
        )

        // Ignored row tap with own delivered row still present -> marks rowAnsweredNothing.
        let withRow = CountdownOrder.drainDecision(
            head: lateRowTap, readLc: 4, isAccountSignedIn: true, signedIn: true,
            fold: fold, answerable: true, cutLc: nil, stopLc: 6, hasOwnDeliveredRow: true, actionClientID: "c1"
        )
        if case .tap(let action, let clearStop, let markRow) = withRow {
            #expect(action.sentState == .ignored && !clearStop && markRow == true)
        } else {
            Issue.record("expected .tap decision")
        }

        // Same ignored row tap after delivered row is already gone (e.g. removed by stopLc=6) -> false.
        let withoutRow = CountdownOrder.drainDecision(
            head: lateRowTap, readLc: 4, isAccountSignedIn: true, signedIn: true,
            fold: fold, answerable: true, cutLc: nil, stopLc: 6, hasOwnDeliveredRow: false, actionClientID: "c1"
        )
        if case .tap(let action, let clearStop, let markRow) = withoutRow {
            #expect(action.sentState == .ignored && !clearStop && markRow == false)
        } else {
            Issue.record("expected .tap decision")
        }

        // Lost at sign-out or not signed in -> never marks rowAnsweredNothing even if row present.
        var lostTap = lateRowTap
        lostTap.lost = true
        let lostDecision = CountdownOrder.drainDecision(
            head: lostTap, readLc: 4, isAccountSignedIn: true, signedIn: true,
            fold: fold, answerable: true, cutLc: nil, stopLc: 6, hasOwnDeliveredRow: true, actionClientID: "c1"
        )
        if case .tap(let action, _, let markRow) = lostDecision {
            #expect(action.sentState == .ignored && markRow == false)
        } else {
            Issue.record("expected .tap decision")
        }

        let signedOutDecision = CountdownOrder.drainDecision(
            head: lateRowTap, readLc: 4, isAccountSignedIn: true, signedIn: false,
            fold: fold, answerable: true, cutLc: nil, stopLc: 6, hasOwnDeliveredRow: true, actionClientID: "c1"
        )
        if case .tap(let action, _, let markRow) = signedOutDecision {
            #expect(action.sentState == .ignored && markRow == false)
        } else {
            Issue.record("expected .tap decision")
        }
    }

    /// M3 pin (`CountdownOrder.drainDecision`, `Reducer.swift:159-165`): a signed-in `.tap` head
    /// is blocked whenever `readLc <= head.lc` — strictly including `readLc == head.lc` — and
    /// drains only once `readLc > head.lc`. A `.cut` head and a signed-out `.tap` are not blocked.
    @Test func drainDecisionBlocksTapWhenReadLcEqualsHeadLcAndAllowsStrictlyGreater() {
        let endMs = Self.nowMs + 600_000
        let fold = CountdownOrderFold(held: true, state: .running, endServerMs: endMs)
        let tapHead = CountdownJournalEntry(
            lc: 5,
            kind: .tap(CountdownJournalTap(
                key: "k1", answer: .going, momentServerMs: Self.nowMs, fromRow: false, unread: false
            )),
            lost: false
        )

        // readLc < head.lc -> blocked.
        let below = CountdownOrder.drainDecision(
            head: tapHead, readLc: 4, isAccountSignedIn: true, signedIn: true,
            fold: fold, answerable: true, cutLc: nil, stopLc: nil, hasOwnDeliveredRow: false, actionClientID: "c-below"
        )
        #expect(below == .blockedWaitingForRead)

        // readLc == head.lc -> MUST STILL BE BLOCKED (strict `>` required; kills `readLc < head.lc`).
        let equal = CountdownOrder.drainDecision(
            head: tapHead, readLc: 5, isAccountSignedIn: true, signedIn: true,
            fold: fold, answerable: true, cutLc: nil, stopLc: nil, hasOwnDeliveredRow: false, actionClientID: "c-equal"
        )
        #expect(equal == .blockedWaitingForRead)

        // readLc > head.lc -> drains as queued `.going`.
        let above = CountdownOrder.drainDecision(
            head: tapHead, readLc: 6, isAccountSignedIn: true, signedIn: true,
            fold: fold, answerable: true, cutLc: nil, stopLc: nil, hasOwnDeliveredRow: false, actionClientID: "c-above"
        )
        if case .tap(let action, let clearStop, let markRow) = above {
            #expect(action.lc == 5)
            #expect(action.value == .going)
            #expect(action.sentState == .queued)
            #expect(clearStop == false)
            #expect(markRow == false)
        } else {
            Issue.record("expected .tap decision when readLc > head.lc")
        }

        // `.cut` at lc == 5 with readLc == 5 is never blocked by the tap read gate.
        let cutHead = CountdownJournalEntry(
            lc: 5,
            kind: .cut(CountdownJournalCut(scope: .chat, conversationServerID: "c1", provisionalWallMs: Self.nowMs)),
            lost: false
        )
        let cutDecision = CountdownOrder.drainDecision(
            head: cutHead, readLc: 5, isAccountSignedIn: true, signedIn: true,
            fold: fold, answerable: true, cutLc: nil, stopLc: nil, hasOwnDeliveredRow: false
        )
        if case .cut(_, let newCutLc) = cutDecision {
            #expect(newCutLc == 5)
        } else {
            Issue.record("expected .cut decision without read gate blocking")
        }

        // Signed-out account (`isAccountSignedIn: false`) is not blocked at readLc == head.lc.
        let signedOut = CountdownOrder.drainDecision(
            head: tapHead, readLc: 5, isAccountSignedIn: false, signedIn: false,
            fold: fold, answerable: true, cutLc: nil, stopLc: nil, hasOwnDeliveredRow: false, actionClientID: "c-out"
        )
        if case .tap(let action, _, _) = signedOut {
            #expect(action.sentState == .ignored)
        } else {
            Issue.record("expected .tap(.ignored) when account is not signed in")
        }
    }

    /// Step 5 pure pin (`CountdownOrder.nextDispatchableAction`, `Reducer.swift:322-325`):
    /// unsampled clock blocks dispatch (G2); any in-flight action blocks all others (one at a time);
    /// lowest `lc` wins regardless of array order; an earlier `unread = true` action blocks both
    /// itself and every higher-`lc` held action until promoted.
    @Test func nextDispatchableActionEnforcesClockGateOneAtATimeLcOrderAndUnreadBarrier() {
        let nowMs = Self.nowMs
        let a1 = CountdownActionRecord(
            lc: 1, key: "k1", clientID: "c1", value: .going, momentServerMs: nowMs, sentState: .queued
        )
        let a2 = CountdownActionRecord(
            lc: 2, key: "k2", clientID: "c2", value: .late, momentServerMs: nowMs, sentState: .queued
        )

        // G2: unsampled clock holds every countdown action.
        let whileUnsampled = CountdownOrder.nextDispatchableAction(actions: [a2, a1], sampledServerNowMs: nil)
        #expect(whileUnsampled == nil)

        // Strict ascending lc order even when input array is unsorted.
        let firstDue = CountdownOrder.nextDispatchableAction(actions: [a2, a1], sampledServerNowMs: nowMs)
        #expect(firstDue?.lc == 1)

        // One at a time: any inFlight action blocks every queued action.
        var inFlightA1 = a1
        inFlightA1.sentState = .inFlight
        let whileInFlight = CountdownOrder.nextDispatchableAction(actions: [inFlightA1, a2], sampledServerNowMs: nowMs)
        #expect(whileInFlight == nil)

        // Settled states (.sent, .refused, .dropped, .ignored) do not block later queued lc.
        for settledState in [CountdownActionSentState.sent(seq: 7), .refused, .dropped, .ignored] {
            var settledA1 = a1
            settledA1.sentState = settledState
            let nextAfterSettled = CountdownOrder.nextDispatchableAction(actions: [settledA1, a2], sampledServerNowMs: nowMs)
            #expect(nextAfterSettled?.lc == 2)
        }

        // Unread hold barrier: an earlier unread action blocks itself AND every higher-lc held action.
        var unreadA1 = a1
        unreadA1.unread = true
        let whileUnread = CountdownOrder.nextDispatchableAction(actions: [a2, unreadA1], sampledServerNowMs: nowMs)
        #expect(whileUnread == nil)
    }

    /// Step 5 / F12 pure pin (`CountdownOrder.shouldDropAtDispatch`, `Reducer.swift:1315-1322`, T24/R11):
    /// drops held pre-end actions ONLY when sampled server time reaches or passes `end`, never
    /// merely because the fold is terminal (e.g. cancelled before `end`); never drops while unsampled,
    /// while unheld, before `end`, or for `postEnd` plain reactions.
    @Test func shouldDropAtDispatchCoversEndCancelUnsampledAndPostEnd() {
        let endMs = Self.nowMs + 60_000
        let runningFold = CountdownOrderFold(held: true, state: .running, endServerMs: endMs)
        let cancelledFold = CountdownOrderFold(held: true, state: .cancelled, endServerMs: endMs)
        let unheldFold = CountdownOrderFold(held: false, state: .running, endServerMs: endMs)
        let answerAction = CountdownActionRecord(
            lc: 1, key: "k1", clientID: "c1", value: .going, momentServerMs: Self.nowMs, sentState: .queued
        )
        let postEndAction = CountdownActionRecord(
            lc: 2, key: "k1", clientID: "c2", value: .none, momentServerMs: endMs + 1_000,
            sentState: .queued, postEnd: true
        )

        #expect(CountdownOrder.shouldDropAtDispatch(action: answerAction, fold: runningFold, sampledServerNowMs: endMs - 1) == false)
        #expect(CountdownOrder.shouldDropAtDispatch(action: answerAction, fold: runningFold, sampledServerNowMs: endMs) == true)
        #expect(CountdownOrder.shouldDropAtDispatch(action: answerAction, fold: runningFold, sampledServerNowMs: endMs + 5_000) == true)
        #expect(CountdownOrder.shouldDropAtDispatch(action: answerAction, fold: runningFold, sampledServerNowMs: nil) == false)
        #expect(CountdownOrder.shouldDropAtDispatch(action: answerAction, fold: cancelledFold, sampledServerNowMs: Self.nowMs) == false)
        #expect(CountdownOrder.shouldDropAtDispatch(action: answerAction, fold: cancelledFold, sampledServerNowMs: endMs) == true)
        #expect(CountdownOrder.shouldDropAtDispatch(action: answerAction, fold: unheldFold, sampledServerNowMs: endMs + 5_000) == false)
        #expect(CountdownOrder.shouldDropAtDispatch(action: postEndAction, fold: runningFold, sampledServerNowMs: endMs + 5_000) == false)
        #expect(CountdownOrder.shouldDropAtDispatch(action: postEndAction, fold: cancelledFold, sampledServerNowMs: endMs + 5_000) == false)
    }
}
