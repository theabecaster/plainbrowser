import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Pure unit tests for the L2 step-A countdown effects decision core (`CountdownEffects` and
/// `CountdownEffectsTypes`), pinning the executable model rules (`World.swift`, `Derived.swift`,
/// `Effects.swift`, `Reducer.swift`, `Rules.swift`), plan §13.3/§13.4/§13.6/§13.7, and the
/// 2026-12-13 lead rulings.
@Suite struct CountdownEffectsCoreTests {
    static let account = "acctA"
    static let nowMs: UInt64 = 10_000_000
    static let wallMs: UInt64 = 10_000_000
    static let cfg = CountdownEffectsConfig.default

    static func context(
        signedInAccountTag: String? = account,
        signOutOpenForAccountTag: String? = nil,
        serverNowMs: UInt64? = nowMs,
        wallNowMs: UInt64 = wallMs,
        bootSession: Int64 = 1,
        isForeground: Bool = true,
        unlocked: Bool = true,
        notifAuth: Bool = true,
        laAuth: Bool = true,
        showPreviewsAlways: Bool = true,
        startRefused: Bool = false,
        drainsCompleted: Int = 1,
        openConversationID: String? = nil
    ) -> CountdownPhoneContext {
        CountdownPhoneContext(
            signedInAccountTag: signedInAccountTag,
            signOutOpenForAccountTag: signOutOpenForAccountTag,
            serverNowMs: serverNowMs,
            wallNowMs: wallNowMs,
            bootSession: bootSession,
            isForeground: isForeground,
            unlocked: unlocked,
            notifAuth: notifAuth,
            laAuth: laAuth,
            showPreviewsAlways: showPreviewsAlways,
            startRefused: startRefused,
            drainsCompleted: drainsCompleted,
            openConversationID: openConversationID
        )
    }

    static func fold(
        key: String = "k1",
        conversationID: String = "c1",
        label: String = "I'm on",
        senderName: String = "Ana",
        isGroup: Bool = false,
        endServerMs: UInt64 = nowMs + 600_000,
        state: CountdownFoldSnapshot.State = .running,
        held: Bool = true,
        void: Bool = false,
        member: Bool = true,
        deleted: Bool = false,
        isMine: Bool = false,
        provisional: Bool = false,
        senderLeft: Bool = false,
        goingNames: [String] = ["Leo"],
        effectiveAnswer: CountdownAnswer? = .going,
        selectionAnswer: CountdownAnswer? = .going,
        isHidden: Bool = false,
        isMuted: Bool = false,
        senderBlocked: Bool = false,
        isSuppressed: Bool = false,
        historyIncomplete: Bool = false
    ) -> CountdownFoldSnapshot {
        CountdownFoldSnapshot(
            key: key,
            conversationID: conversationID,
            messageID: "m-" + key,
            thread: "t1",
            title: isGroup ? "Game night" : senderName,
            senderName: senderName,
            senderAccountID: "s1",
            isGroup: isGroup,
            label: label,
            seq: 7,
            startServerMs: nowMs - 60_000,
            endServerMs: endServerMs,
            state: state,
            held: held,
            void: void,
            member: member,
            deleted: deleted,
            isMine: isMine,
            provisional: provisional,
            senderLeft: senderLeft,
            goingNames: goingNames,
            effectiveAnswer: effectiveAnswer,
            selectionAnswer: selectionAnswer,
            isHidden: isHidden,
            isMuted: isMuted,
            senderBlocked: senderBlocked,
            isSuppressed: isSuppressed,
            historyIncomplete: historyIncomplete
        )
    }

    static func card(
        id: String = "card-1",
        key: String = "k1",
        accountTag: String? = account,
        isPushed: Bool = false,
        endServerMs: UInt64 = nowMs + 600_000,
        zero: Bool = false,
        stamp: Int64 = 10_060,
        appliedStamp: Int64? = nil,
        staleWallMs: UInt64? = nowMs + 600_000,
        drawn: CountdownRecordContent? = nil
    ) -> CountdownCardSnapshot {
        CountdownCardSnapshot(
            id: id,
            key: key,
            accountTag: accountTag,
            isPushed: isPushed,
            content: CountdownCardContent(endServerMs: endServerMs, zero: zero, stamp: stamp),
            appliedStamp: appliedStamp ?? stamp,
            staleWallMs: staleWallMs,
            drawn: drawn
        )
    }

    static func request(
        key: String = "k1",
        accountTag: String? = account,
        id: String? = nil,
        fireWallMs: UInt64 = nowMs + 600_000,
        endServerMs: UInt64 = nowMs + 600_000,
        redacted: Bool = false,
        dueOpen: Bool = false,
        title: String = "Ana",
        subtitle: String = CountdownWords.now,
        body: String = "I'm on"
    ) -> CountdownRequestSnapshot {
        let resolvedID = id ?? (accountTag.map { CountdownEffects.reminderID(accountTag: $0, key: key) } ?? (CountdownEffects.reminderIDPrefix + key))
        return CountdownRequestSnapshot(
            id: resolvedID,
            key: key,
            accountTag: accountTag,
            fireWallMs: fireWallMs,
            endServerMs: endServerMs,
            redacted: redacted,
            dueOpen: dueOpen,
            title: title,
            subtitle: subtitle,
            body: body
        )
    }

    static func deliveredRow(
        key: String = "k1",
        accountTag: String? = account,
        id: String? = nil,
        words: CountdownWordsVisibility = .full,
        endServerMs: UInt64 = nowMs - 1_000,
        body: String = "I'm on"
    ) -> CountdownDeliveredRowSnapshot {
        let resolvedID = id ?? (accountTag.map { CountdownEffects.reminderID(accountTag: $0, key: key) } ?? (CountdownEffects.reminderIDPrefix + key))
        return CountdownDeliveredRowSnapshot(
            id: resolvedID,
            key: key,
            accountTag: accountTag,
            words: words,
            endServerMs: endServerMs,
            body: body
        )
    }

    // MARK: Removal Table (`Effects.swift` `Removal`)

    /// Pins model `Effects.swift` `Removal.readback`, `Removal.row`, `Removal.rule`, and
    /// `Removal.afterAddRule` across all 13 `CountdownRemoval` cases (§13.3 steps 1–4, §13.7).
    @Test func removalTableMatchesModel() {
        let expected: [(CountdownRemoval, CountdownReadback, Bool, String, String)] = [
            (.notSignedIn, .fired, false, CountdownEffectsRule.signOutLateAddRemoved, CountdownEffectsRule.wantsEndedAfterAdd),
            (.signOut, .fired, true, CountdownEffectsRule.signOutRemove, CountdownEffectsRule.wantsEndedAfterAdd),
            (.nseMark, .consumed, true, CountdownEffectsRule.nseMarkRemoves, CountdownEffectsRule.nseMarkAfterAdd),
            (.stopMark, .fired, true, CountdownEffectsRule.stopMarkRemoves, CountdownEffectsRule.stopMarkAfterAdd),
            (.wantsEnded, .fired, true, CountdownEffectsRule.wantsEndedRemoved, CountdownEffectsRule.wantsEndedAfterAdd),
            (.notHeld, .fired, true, CountdownEffectsRule.wantsEndedRemoved, CountdownEffectsRule.wantsEndedAfterAdd),
            (.consumed, .consumed, false, CountdownEffectsRule.consumedPendingRemoved, CountdownEffectsRule.rangDuringAdd),
            (.rang, .consumed, false, CountdownEffectsRule.rangDuringAdd, CountdownEffectsRule.rangDuringAdd),
            (.pastGrace, .consumed, true, CountdownEffectsRule.pastGrace, CountdownEffectsRule.wantsEndedAfterAdd),
            (.hiddenDue, .fired, true, CountdownEffectsRule.hiddenDueRemoved, CountdownEffectsRule.wantsEndedAfterAdd),
            (.words, .fired, false, CountdownEffectsRule.hideAtOnce, CountdownEffectsRule.wantsEndedAfterAdd),
            (.early, .rang, false, CountdownEffectsRule.obsoleteRemoved, CountdownEffectsRule.endMovedAfterAdd),
            (.replace, .fired, false, CountdownEffectsRule.replace, CountdownEffectsRule.wantsEndedAfterAdd),
        ]
        #expect(expected.count == CountdownRemoval.allCases.count)
        for (removal, readback, removesRow, rule, afterAddRule) in expected {
            #expect(removal.readback == readback, "\(removal) readback")
            #expect(removal.removesRow == removesRow, "\(removal) removesRow")
            #expect(removal.rule == rule, "\(removal) rule")
            #expect(removal.afterAddRule == afterAddRule, "\(removal) afterAddRule")
        }
    }

    /// Pins model `Effects.swift` `desired` removal priority order and `atOnce` classification
    /// (§13.3 steps 1–4, §13.9).
    @Test func desiredRemovalReasonsAndAtOnce() {
        let baseFold = Self.fold()
        let baseCtx = Self.context()

        // 1. Not signed in (atOnce: false).
        let signedOut = CountdownEffects.desired(
            CountdownKeyInput(key: "k1", fold: baseFold),
            Self.context(signedInAccountTag: nil),
            totalLiveCards: 0, Self.cfg
        )
        #expect(signedOut.request == .none(.notSignedIn, atOnce: false))

        // 2. NSE mark wins over stopMark and Wants failure (atOnce: true).
        var nseLocal = CountdownLocalState(nseMark: true)
        nseLocal.stopMark = true
        let nse = CountdownEffects.desired(
            CountdownKeyInput(key: "k1", fold: baseFold, local: nseLocal),
            baseCtx, totalLiveCards: 0, Self.cfg
        )
        #expect(nse.request == .none(.nseMark, atOnce: true))

        // 3. Stop mark wins over Wants failure (atOnce: true).
        let stop = CountdownEffects.desired(
            CountdownKeyInput(key: "k1", fold: baseFold, local: CountdownLocalState(stopMark: true)),
            baseCtx, totalLiveCards: 0, Self.cfg
        )
        #expect(stop.request == .none(.stopMark, atOnce: true))

        // 4. Sign-out open on held countdown -> .signOut (atOnce: true).
        let signOut = CountdownEffects.desired(
            CountdownKeyInput(key: "k1", fold: baseFold),
            Self.context(signedInAccountTag: Self.account, signOutOpenForAccountTag: Self.account),
            totalLiveCards: 0, Self.cfg
        )
        #expect(signOut.request == .none(.signOut, atOnce: true))

        // 5. Wants ended on held countdown -> .wantsEnded (atOnce: true).
        let cancelled = CountdownEffects.desired(
            CountdownKeyInput(key: "k1", fold: Self.fold(state: .cancelled)),
            baseCtx, totalLiveCards: 0, Self.cfg
        )
        #expect(cancelled.request == .none(.wantsEnded, atOnce: true))

        // 6. Consumed -> .consumed (atOnce: true).
        let consumed = CountdownEffects.desired(
            CountdownKeyInput(key: "k1", fold: baseFold, local: CountdownLocalState(rem: .consumed)),
            baseCtx, totalLiveCards: 0, Self.cfg
        )
        #expect(consumed.request == .none(.consumed, atOnce: true))

        // 7. Delivered row present -> .rang (atOnce: true).
        let rang = CountdownEffects.desired(
            CountdownKeyInput(key: "k1", fold: baseFold, deliveredRow: Self.deliveredRow(endServerMs: baseFold.endServerMs)),
            baseCtx, totalLiveCards: 0, Self.cfg
        )
        #expect(rang.request == .none(.rang, atOnce: true))

        // 8. At or past end + grace -> .pastGrace (atOnce: false).
        let pastGraceFold = Self.fold(endServerMs: Self.nowMs - Self.cfg.lateReminderGraceMs)
        let pastGrace = CountdownEffects.desired(
            CountdownKeyInput(key: "k1", fold: pastGraceFold),
            baseCtx, totalLiveCards: 0, Self.cfg
        )
        #expect(pastGrace.request == .none(.pastGrace, atOnce: false))

        // 9. Not held -> .notHeld (atOnce: false), never misclassified as .pastGrace.
        let notHeld = CountdownEffects.desired(
            CountdownKeyInput(key: "k1", fold: nil),
            baseCtx, totalLiveCards: 0, Self.cfg
        )
        #expect(notHeld.request == .none(.notHeld, atOnce: false))
    }

    // MARK: R5 Rules in the Core (`Effects.swift`, `Reducer.swift` R5 design (b))

    /// Pins R5 design (b) (`Reducer.swift` `takeTap` `R5.cantEndsCardsFirst`, `Effects.swift`
    /// `desired` `13.4#8a` & `stopStep` `13.7.queueClosesStop`): a stop ends every local card of
    /// the countdown first, before any other card work.
    @Test func r5StopEndsEveryLocalCardFirst() {
        let c1 = Self.card(id: "local-1", isPushed: false)
        let c2 = Self.card(id: "local-2", isPushed: false)
        var local = CountdownLocalState()
        local.stopMark = true
        local.stopEndOpen = [c1.id, c2.id]
        local.verifiedCardIDs = [c1.id, c2.id]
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

    /// Pins R5 design (b) (`Reducer.swift` `advance(.cardStart)` post-start check, `Effects.swift`
    /// `desired` `13.4#8a`): a local card that lands while a stop mark holds is immediately caught
    /// by `desired.ends` (`13.4#8a`) and ended by `cardStep`.
    @Test func r5LocalCardLandingUnderStopCaughtByPostStartCheck() {
        let landed = Self.card(id: "late-local", isPushed: false)
        var local = CountdownLocalState()
        local.stopMark = true
        local.verifiedCardIDs = [landed.id]
        let input = CountdownKeyInput(key: "k1", fold: Self.fold(), local: local, liveCards: [landed])
        let ctx = Self.context()

        let d = CountdownEffects.desired(input, ctx, totalLiveCards: 1, Self.cfg)
        #expect(d.ends.contains(where: { $0.id == landed.id && $0.rule == CountdownEffectsRule.cardWrongAccountOrStop }))

        let work = CountdownEffects.cardStep(input, d, ctx, Self.cfg)
        #expect(work == .begin(.cardEnd(key: "k1", cardID: landed.id, stop: false), rule: CountdownEffectsRule.cardWrongAccountOrStop))
    }

    /// Pins R5 owner-accepted bound (`Reducer.swift` `deliverStart`, `Effects.swift` `desired`
    /// `13.4#8a` & `effectWork(.pass)`): a pushed card arriving under a stop mark is ended at the
    /// pass via `13.4#8a`, even if the countdown is not yet held (before any qualifying drain).
    @Test func r5PushedCardUnderStopEndsAtPass() {
        let pushed = Self.card(id: "pushed-1", isPushed: true)
        var local = CountdownLocalState()
        local.stopMark = true
        local.seenDrainByCardID[pushed.id] = 5
        let ctx = Self.context(drainsCompleted: 5)

        // Held countdown: ended at pass by 13.4#8a.
        let heldInput = CountdownKeyInput(key: "k1", fold: Self.fold(), local: local, liveCards: [pushed])
        #expect(
            CountdownEffects.effectWork(heldInput, ctx, totalLiveCards: 1, Self.cfg, scope: .pass)
                == .begin(.cardEnd(key: "k1", cardID: pushed.id, stop: false), rule: CountdownEffectsRule.cardWrongAccountOrStop)
        )

        // Unheld countdown (no qualifying drain yet): stop mark still ends it at once by 13.4#8a.
        let unheldInput = CountdownKeyInput(key: "k1", fold: nil, local: local, liveCards: [pushed])
        #expect(
            CountdownEffects.effectWork(unheldInput, ctx, totalLiveCards: 1, Self.cfg, scope: .pass)
                == .begin(.cardEnd(key: "k1", cardID: pushed.id, stop: false), rule: CountdownEffectsRule.cardWrongAccountOrStop)
        )
    }

    // MARK: Model L8 — No Pushed-Card Time "Conflict" End (Lead Ruling #1)

    /// Pins model L8 (`Properties.swift` `pushedTimeFromServer`, `Effects.swift` `desired` and
    /// `cardStep`, lead ruling 2026-12-13 #1): Plain never ends a pushed card for a time mismatch
    /// with the fold and never rewrites a pushed card's `e` or `z` on redraw.
    @Test func pushedCardTimeMismatchNeverEndedOrRewritten() {
        let fold = Self.fold(endServerMs: Self.nowMs + 600_000)
        // Pushed card disagrees wildly on endServerMs and even reports zero == true while running.
        let pushed = Self.card(
            id: "pushed-1",
            isPushed: true,
            endServerMs: Self.nowMs + 1_200_000,
            zero: true,
            stamp: 42,
            appliedStamp: 42,
            staleWallMs: Self.wallMs + 1_200_000,
            drawn: nil
        )
        let ctx = Self.context()
        let record = CountdownEffects.computeRecord(fold, ctx, rev: 1)
        let input = CountdownKeyInput(key: "k1", fold: fold, liveCards: [pushed], record: record)

        let d = CountdownEffects.desired(input, ctx, totalLiveCards: 1, Self.cfg)
        #expect(d.ends.isEmpty)

        // Redraw re-sends the pushed card's own content verbatim at its appliedStamp (42).
        let work = CountdownEffects.cardStep(input, d, ctx, Self.cfg)
        #expect(
            work == .begin(
                .cardRedraw(
                    key: "k1",
                    cardID: pushed.id,
                    content: pushed.content,
                    stamp: 42,
                    staleWallMs: Self.wallMs + 1_200_000
                ),
                rule: CountdownEffectsRule.cardRedraw
            )
        )
    }

    // MARK: Multi-Countdown Budget & Room (`Rules.swift` reminder #4, card #9)

    /// Pins §13.3 step 3 and `Rules.swift` reminder row 4 (`13.3#4`): `reminderBudgetAllowedKeys`
    /// keeps at most `CountdownChoices.reminderBudget` (20) keys, prioritizing due requests first,
    /// then soonest `endServerMs` with ties by smaller `key`; out-of-budget non-due requests are
    /// removed with `13.3#4` and out-of-budget unarmed countdowns are not added.
    @Test func reminderBudgetRankingAndEviction() {
        let ctx = Self.context()
        var inputs: [CountdownKeyInput] = []

        // 1 due request with a far-future fold end: must still rank first and survive.
        let dueKey = "z-due"
        let dueFold = Self.fold(key: dueKey, endServerMs: Self.nowMs + 9_000_000)
        let dueReq = Self.request(key: dueKey, fireWallMs: Self.wallMs + 1_000, endServerMs: dueFold.endServerMs)
        inputs.append(CountdownKeyInput(key: dueKey, fold: dueFold, local: CountdownLocalState(rem: .armed), pendingRequest: dueReq))

        // 18 unique soonest ends (ends at +100s .. +117s).
        for i in 0..<18 {
            let key = String(format: "k-%02d", i)
            let end = Self.nowMs + UInt64((100 + i) * 1_000)
            inputs.append(CountdownKeyInput(key: key, fold: Self.fold(key: key, endServerMs: end)))
        }

        // 3 tied at +200s: only the smallest key ("tie-a") fits in the 20th slot; "tie-b" and "tie-c" lose.
        let tieEnd = Self.nowMs + 200_000
        let tieA = CountdownKeyInput(key: "tie-a", fold: Self.fold(key: "tie-a", endServerMs: tieEnd))
        let tieBReq = Self.request(key: "tie-b", fireWallMs: tieEnd, endServerMs: tieEnd)
        let tieB = CountdownKeyInput(
            key: "tie-b", fold: Self.fold(key: "tie-b", endServerMs: tieEnd),
            local: CountdownLocalState(rem: .armed), pendingRequest: tieBReq
        )
        let tieC = CountdownKeyInput(key: "tie-c", fold: Self.fold(key: "tie-c", endServerMs: tieEnd))
        inputs.append(contentsOf: [tieC, tieB, tieA])

        let allowed = CountdownEffects.reminderBudgetAllowedKeys(inputs, ctx, Self.cfg)
        #expect(allowed.count == CountdownChoices.reminderBudget)
        #expect(allowed.contains(dueKey))
        #expect(allowed.contains("tie-a"))
        #expect(!allowed.contains("tie-b"))
        #expect(!allowed.contains("tie-c"))

        // Pending non-due request outside budget -> evicted with 13.3#4, readback .fired, row kept.
        let tieBDesired = CountdownEffects.desired(tieB, ctx, totalLiveCards: 0, Self.cfg, inReminderBudget: false)
        #expect(
            CountdownEffects.reminderStep(tieB, tieBDesired, ctx, Self.cfg, inReminderBudget: false)
                == .begin(
                    .remRemove(key: "tie-b", id: tieBReq.id, readback: .fired, stop: false, delivered: false, andThen: nil),
                    rule: CountdownEffectsRule.budgetEvicted
                )
        )

        // Unarmed candidate outside budget -> desired.add == false, reminderStep == nil.
        let tieCDesired = CountdownEffects.desired(tieC, ctx, totalLiveCards: 0, Self.cfg, inReminderBudget: false)
        #expect(tieCDesired.add == false)
        #expect(CountdownEffects.reminderStep(tieC, tieCDesired, ctx, Self.cfg, inReminderBudget: false) == nil)
    }

    /// Pins §13.4 row 9, `Rules.swift` card row 9 (`13.4#9`), and §13.6 `CardStartable`: room
    /// eviction ends **local** cards only (latest `endServerMs` first, ties by greater `key`),
    /// never pushed cards; local start order picks soonest ends first (ties by smaller `key`).
    @Test func cardRoomRankingAndPushedProtection() throws {
        let ctx = Self.context()

        // 1. Three local cards -> evict latest end.
        let l1 = CountdownKeyInput(key: "k1", fold: Self.fold(key: "k1", endServerMs: Self.nowMs + 100_000),
                                   liveCards: [Self.card(id: "c1", key: "k1", isPushed: false, endServerMs: Self.nowMs + 100_000)])
        let l2 = CountdownKeyInput(key: "k2", fold: Self.fold(key: "k2", endServerMs: Self.nowMs + 300_000),
                                   liveCards: [Self.card(id: "c2", key: "k2", isPushed: false, endServerMs: Self.nowMs + 300_000)])
        let l3 = CountdownKeyInput(key: "k3", fold: Self.fold(key: "k3", endServerMs: Self.nowMs + 200_000),
                                   liveCards: [Self.card(id: "c3", key: "k3", isPushed: false, endServerMs: Self.nowMs + 200_000)])
        let evictLatest = try #require(CountdownEffects.cardRoomEviction([l1, l2, l3], ctx, Self.cfg))
        #expect(evictLatest.key == "k2" && evictLatest.cardID == "c2" && evictLatest.rule == CountdownEffectsRule.cardRoomEvicted)

        // 2. Three local cards with tied end -> evict greater key.
        let tEnd = Self.nowMs + 200_000
        let ta = CountdownKeyInput(key: "a", fold: Self.fold(key: "a", endServerMs: tEnd),
                                   liveCards: [Self.card(id: "ca", key: "a", isPushed: false, endServerMs: tEnd)])
        let tb = CountdownKeyInput(key: "b", fold: Self.fold(key: "b", endServerMs: tEnd),
                                   liveCards: [Self.card(id: "cb", key: "b", isPushed: false, endServerMs: tEnd)])
        let tc = CountdownKeyInput(key: "c", fold: Self.fold(key: "c", endServerMs: tEnd),
                                   liveCards: [Self.card(id: "cc", key: "c", isPushed: false, endServerMs: tEnd)])
        let evictTie = try #require(CountdownEffects.cardRoomEviction([ta, tb, tc], ctx, Self.cfg))
        #expect(evictTie.key == "c" && evictTie.cardID == "cc" && evictTie.rule == CountdownEffectsRule.cardRoomEvicted)

        // 3. Two pushed cards (later ends) + one local card (soonest end) -> evicts the local card only.
        let p1 = CountdownKeyInput(key: "p1", fold: Self.fold(key: "p1", endServerMs: Self.nowMs + 800_000),
                                   liveCards: [Self.card(id: "cp1", key: "p1", isPushed: true, endServerMs: Self.nowMs + 800_000)])
        let p2 = CountdownKeyInput(key: "p2", fold: Self.fold(key: "p2", endServerMs: Self.nowMs + 900_000),
                                   liveCards: [Self.card(id: "cp2", key: "p2", isPushed: true, endServerMs: Self.nowMs + 900_000)])
        let evictLocalOnly = try #require(CountdownEffects.cardRoomEviction([p1, p2, l1], ctx, Self.cfg))
        #expect(evictLocalOnly.key == "k1" && evictLocalOnly.cardID == "c1")

        // 4. Three pushed cards, zero local -> never ends a pushed card for room.
        let p3 = CountdownKeyInput(key: "p3", fold: Self.fold(key: "p3", endServerMs: Self.nowMs + 950_000),
                                   liveCards: [Self.card(id: "cp3", key: "p3", isPushed: true, endServerMs: Self.nowMs + 950_000)])
        #expect(CountdownEffects.cardRoomEviction([p1, p2, p3], ctx, Self.cfg) == nil)

        // 5. Start order: soonest end first, ties by smaller key, capped at maxActivities (2).
        let s1 = CountdownKeyInput(key: "b", fold: Self.fold(key: "b", endServerMs: Self.nowMs + 200_000))
        let s2 = CountdownKeyInput(key: "a", fold: Self.fold(key: "a", endServerMs: Self.nowMs + 200_000))
        let s3 = CountdownKeyInput(key: "c", fold: Self.fold(key: "c", endServerMs: Self.nowMs + 100_000))
        #expect(CountdownEffects.cardStartOrder([s1, s2, s3], ctx, Self.cfg) == ["c", "a"])
    }

    // MARK: G2 Unsampled Clock (Lead Ruling #4)

    /// Pins model G2 (`Derived.swift` `now`/`armable`/`cardStartable`, `Effects.swift` `desired`
    /// and `reminderStep` `.unknown`, lead ruling 2026-12-13 #4): before the first server sample
    /// this boot (`serverNowMs == nil`), nothing is armed or started, and pending requests stay
    /// untouched except unredacted requests for hidden messages.
    @Test func g2UnsampledClockHoldsPendingAndBlocksAddOrStart() {
        let unsampled = Self.context(serverNowMs: nil)
        let f = Self.fold()

        // No pending request: nothing armed, no local card started, no boundary timer.
        let empty = CountdownKeyInput(key: "k1", fold: f)
        let dEmpty = CountdownEffects.desired(empty, unsampled, totalLiveCards: 0, Self.cfg)
        #expect(dEmpty.request == .unknown(redacted: false))
        #expect(dEmpty.add == false)
        #expect(dEmpty.start == false)
        #expect(CountdownEffects.armable(empty, unsampled, Self.cfg) == false)
        #expect(CountdownEffects.cardStartable(empty, totalLiveCards: 0, unsampled, Self.cfg) == false)
        #expect(CountdownEffects.effectWork(empty, unsampled, totalLiveCards: 0, Self.cfg) == nil)
        #expect(CountdownEffects.nextBoundaryMs([empty], unsampled, Self.cfg) == nil)

        // Pending request stays untouched while unsampled (even if fireWallMs differs).
        let pendingReq = Self.request(fireWallMs: Self.wallMs + 50_000, endServerMs: f.endServerMs, redacted: false)
        let withPending = CountdownKeyInput(key: "k1", fold: f, local: CountdownLocalState(rem: .armed), pendingRequest: pendingReq)
        let dPending = CountdownEffects.desired(withPending, unsampled, totalLiveCards: 0, Self.cfg)
        #expect(dPending.request == .unknown(redacted: false))
        #expect(CountdownEffects.reminderStep(withPending, dPending, unsampled, Self.cfg) == nil)

        // Hidden message with unredacted pending request: removed even without a clock sample (§13.3 step 2).
        let hiddenUnredacted = CountdownKeyInput(
            key: "k1", fold: Self.fold(isHidden: true), local: CountdownLocalState(rem: .armed), pendingRequest: pendingReq
        )
        let dHidden = CountdownEffects.desired(hiddenUnredacted, unsampled, totalLiveCards: 0, Self.cfg)
        #expect(dHidden.request == .unknown(redacted: true))
        #expect(
            CountdownEffects.reminderStep(hiddenUnredacted, dHidden, unsampled, Self.cfg)
                == .begin(
                    .remRemove(key: "k1", id: pendingReq.id, readback: .fired, stop: false, delivered: true, andThen: nil),
                    rule: CountdownEffectsRule.hiddenDueRemoved
                )
        )

        // Hidden message with already-redacted pending request: stays.
        let redactedReq = Self.request(fireWallMs: Self.wallMs + 50_000, endServerMs: f.endServerMs, redacted: true)
        let hiddenRedacted = CountdownKeyInput(
            key: "k1", fold: Self.fold(isHidden: true), local: CountdownLocalState(rem: .armed), pendingRequest: redactedReq
        )
        let dHiddenRedacted = CountdownEffects.desired(hiddenRedacted, unsampled, totalLiveCards: 0, Self.cfg)
        #expect(CountdownEffects.reminderStep(hiddenRedacted, dHiddenRedacted, unsampled, Self.cfg) == nil)
    }

    // MARK: Per-Boot `goneBoot` (Lead Ruling #3, §13.4 Rows 11–12)

    /// Pins §13.4 rows 11–12 (`Derived.swift` `gone`/`cardKept`/`cardStartable`, `Reducer.swift`
    /// `reconciled`, lead ruling 2026-12-13 #3): a swiped card suppresses the countdown only during
    /// the same boot session (`goneBoot == bootSession`); Plain's own `ending` never sets `goneBoot`.
    @Test func goneBootIsScopedToCurrentBoot() {
        let boot1 = Self.context(bootSession: 100)
        let boot2 = Self.context(bootSession: 101)

        // Card seen in boot 100 disappears without Plain ending it -> goneBoot = 100, rule 13.4#11.
        var swipedLocal = CountdownLocalState()
        swipedLocal.seenBoot = 100
        swipedLocal.seenCardIDs = ["c1"]
        let rec = CountdownEffects.reconciled(CountdownKeyInput(key: "k1", fold: Self.fold(), local: swipedLocal), boot1)
        #expect(rec.changed)
        #expect(rec.local.goneBoot == 100)
        #expect(rec.rulesHit == [CountdownEffectsRule.cardGoneForBoot])

        // Same boot: suppressed.
        let inSameBoot = CountdownKeyInput(key: "k1", fold: Self.fold(), local: rec.local)
        #expect(CountdownEffects.gone(rec.local, boot1))
        #expect(CountdownEffects.cardKept(inSameBoot, pushed: false, boot1, Self.cfg) == false)
        #expect(CountdownEffects.cardStartable(inSameBoot, totalLiveCards: 0, boot1, Self.cfg) == false)

        // Next boot: no longer gone; reconciled resets seenBoot without re-marking gone.
        let afterReboot = CountdownEffects.reconciled(inSameBoot, boot2)
        #expect(afterReboot.local.seenBoot == 101)
        #expect(afterReboot.local.goneBoot == 100)
        #expect(CountdownEffects.gone(afterReboot.local, boot2) == false)
        #expect(CountdownEffects.cardKept(CountdownKeyInput(key: "k1", fold: Self.fold(), local: afterReboot.local), pushed: false, boot2, Self.cfg))
        #expect(CountdownEffects.cardStartable(CountdownKeyInput(key: "k1", fold: Self.fold(), local: afterReboot.local), totalLiveCards: 0, boot2, Self.cfg))

        // Plain's own end (in endingCardIDs or stopEndOpen) disappearing is NEVER gone (G13).
        var ownEndLocal = CountdownLocalState()
        ownEndLocal.seenBoot = 100
        ownEndLocal.seenCardIDs = ["c1"]
        ownEndLocal.endingCardIDs = ["c1"]
        let ownRec = CountdownEffects.reconciled(CountdownKeyInput(key: "k1", fold: Self.fold(), local: ownEndLocal), boot1)
        #expect(ownRec.local.goneBoot == nil)
        #expect(ownRec.local.seenCardIDs.isEmpty)
        #expect(ownRec.local.endingCardIDs.isEmpty)
        #expect(ownRec.rulesHit.isEmpty)
    }

    // MARK: Edited Delivered Row Rule Outside Model (Lead Ruling #2)

    /// Pins the explicit outside-the-model rule `edit.deliveredRowGoes` (lead ruling 2026-12-13 #2;
    /// preserves `CountdownReminderPlanner`'s `editedDeliveredGoes`): a delivered reminder row whose
    /// message words were edited is removed; unedited rows, hidden rows (model `13.3.rowRemoved`),
    /// and redacted rows keep their exact model behavior.
    @Test func editedDeliveredRowUsesExplicitEditRule() {
        let ctx = Self.context()
        let endedAt = Self.nowMs - 1_000
        let f = Self.fold(label: "I'm on", endServerMs: endedAt)

        // Unedited delivered row stays.
        let sameRow = Self.deliveredRow(words: .full, endServerMs: endedAt, body: "I'm on")
        let dSame = CountdownEffects.desired(CountdownKeyInput(key: "k1", fold: f, deliveredRow: sameRow), ctx, totalLiveCards: 0, Self.cfg)
        #expect(dSame.rowGoesRule == nil)

        // Edited message words -> removed by `edit.deliveredRowGoes`.
        let editedFold = Self.fold(label: "I'm in", endServerMs: endedAt)
        let editedInput = CountdownKeyInput(key: "k1", fold: editedFold, deliveredRow: sameRow)
        let dEdited = CountdownEffects.desired(editedInput, ctx, totalLiveCards: 0, Self.cfg)
        #expect(dEdited.rowGoesRule == CountdownEffectsRule.editDeliveredRowGoes)
        #expect(
            CountdownEffects.reminderStep(editedInput, dEdited, ctx, Self.cfg)
                == .begin(.rowRemove(key: "k1", id: sameRow.id), rule: CountdownEffectsRule.editDeliveredRowGoes)
        )

        // Group chat body includes "Sender: " prefix.
        let groupFold = Self.fold(label: "I'm in", senderName: "Ana", isGroup: true, endServerMs: endedAt)
        let groupSame = Self.deliveredRow(words: .full, endServerMs: endedAt, body: "Ana: I'm in")
        let groupOld = Self.deliveredRow(words: .full, endServerMs: endedAt, body: "Ana: I'm on")
        #expect(CountdownEffects.desired(CountdownKeyInput(key: "k1", fold: groupFold, deliveredRow: groupSame), ctx, totalLiveCards: 0, Self.cfg).rowGoesRule == nil)
        #expect(CountdownEffects.desired(CountdownKeyInput(key: "k1", fold: groupFold, deliveredRow: groupOld), ctx, totalLiveCards: 0, Self.cfg).rowGoesRule == CountdownEffectsRule.editDeliveredRowGoes)

        // Hidden message with full row still takes the model's `13.3.rowRemoved` first.
        let hiddenEdited = Self.fold(label: "I'm in", endServerMs: endedAt, isHidden: true)
        #expect(
            CountdownEffects.desired(CountdownKeyInput(key: "k1", fold: hiddenEdited, deliveredRow: sameRow), ctx, totalLiveCards: 0, Self.cfg).rowGoesRule
                == CountdownEffectsRule.rowRemoved
        )

        // Redacted delivered row is unaffected by a label edit.
        let redactedRow = Self.deliveredRow(words: .redacted, endServerMs: endedAt, body: CountdownWords.countdown)
        #expect(
            CountdownEffects.desired(CountdownKeyInput(key: "k1", fold: editedFold, deliveredRow: redactedRow), ctx, totalLiveCards: 0, Self.cfg).rowGoesRule == nil
        )
    }

    // MARK: Reminder ID Helpers (Lead Ruling #6)

    /// Pins §13.3 reminder ID scoping and lead ruling 2026-12-13 #6: builds
    /// `countdown.<accountTag>.<key>`, parses both 3-part and legacy 2-part `countdown.<key>`,
    /// rejects malformed IDs, and cleans up legacy reminders at launch and sign-out.
    @Test func reminderIDBuildParseAndLegacyCleanup() throws {
        let built = CountdownEffects.reminderID(accountTag: "acct_1-A", key: "key_9-Z")
        #expect(built == "countdown.acct_1-A.key_9-Z")

        let parsedNew = try #require(CountdownEffects.parseReminderID(built))
        #expect(parsedNew == ParsedCountdownReminderID(accountTag: "acct_1-A", key: "key_9-Z"))
        #expect(!parsedNew.isLegacy)

        let parsedLegacy = try #require(CountdownEffects.parseReminderID("countdown.key_9-Z"))
        #expect(parsedLegacy == ParsedCountdownReminderID(accountTag: nil, key: "key_9-Z"))
        #expect(parsedLegacy.isLegacy)

        for invalid in ["", "countdown", "countdown.", "countdown..k1", "countdown.acct.", "countdown.a.b.c", "other.acct.k1"] {
            #expect(CountdownEffects.parseReminderID(invalid) == nil, "should reject \(invalid)")
        }

        // Launch with legacy 2-part pending request: reconciled keeps .armed, desired removes it
        // as .notSignedIn so the next pass can arm the 3-part identifier.
        let legacyReq = Self.request(key: "k1", accountTag: nil, id: "countdown.k1")
        let legacyInput = CountdownKeyInput(key: "k1", fold: Self.fold(), local: CountdownLocalState(rem: .armed), pendingRequest: legacyReq)
        let ctx = Self.context()
        #expect(CountdownEffects.reconciled(legacyInput, ctx).local.rem == .armed)
        let dLaunch = CountdownEffects.desired(legacyInput, ctx, totalLiveCards: 0, Self.cfg)
        #expect(dLaunch.request == .none(.notSignedIn, atOnce: false))
        #expect(
            CountdownEffects.reminderStep(legacyInput, dLaunch, ctx, Self.cfg)
                == .begin(
                    .remRemove(key: "k1", id: "countdown.k1", readback: .fired, stop: false, delivered: false, andThen: nil),
                    rule: CountdownEffectsRule.signOutLateAddRemoved
                )
        )

        // Sign-out also removes legacy 2-part pending requests.
        let signOutCtx = Self.context(signedInAccountTag: nil, signOutOpenForAccountTag: Self.account)
        #expect(
            CountdownEffects.effectWork(legacyInput, signOutCtx, totalLiveCards: 0, Self.cfg, scope: .first)
                == .begin(
                    .remRemove(key: "k1", id: "countdown.k1", readback: .fired, stop: false, delivered: true, andThen: nil),
                    rule: CountdownEffectsRule.signOutRemove
                )
        )
    }

    // MARK: Three Writers of `rem`, At-Once Removals, Late Grace & Card Rules

    /// Pins model G8 & G13 (`Effects.swift` `recordIntent`, `recordResult`, `owedAtOnce`,
    /// `reminderStep`; `Reducer.swift` `reconciled`, `earlyFor`): monotonic `.consumed`,
    /// final-fact-first reconcile, early +5 removal, Hide reaching in-flight unredacted adds, and
    /// late-grace replace vs `pastGrace`.
    @Test func threeWritersAtOnceAndLateGrace() {
        let ctx = Self.context()
        let f = Self.fold()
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
        #expect(local.rem == .arming(fireServerMs: f.endServerMs))
        #expect(local.verificationEndServerMs == f.endServerMs)

        CountdownEffects.recordResult(&local, result: .added(pending: true, failed: false, fired: false), byOp: true)
        #expect(local.rem == .armed)

        // Pending still present while .removing -> final fact wins (.armed).
        CountdownEffects.recordIntent(&local, op: .remRemove(key: "k1", id: addPayload.id, readback: .consumed, stop: false, delivered: false, andThen: nil), fold: f)
        #expect(local.rem == .removing(decidedConsumed: true))
        let stillPending = CountdownEffects.reconciled(
            CountdownKeyInput(key: "k1", fold: f, local: local, pendingRequest: Self.request()), ctx
        )
        #expect(stillPending.local.rem == .armed)

        // Armed and gone -> consumed with 13.3#5; later recordResult/recordIntent never leaves .consumed.
        let goneRec = CountdownEffects.reconciled(CountdownKeyInput(key: "k1", fold: f, local: stillPending.local), ctx)
        #expect(goneRec.local.rem == .consumed)
        #expect(goneRec.rulesHit == [CountdownEffectsRule.consumedReadback])
        var consumedLocal = goneRec.local
        CountdownEffects.recordIntent(&consumedLocal, op: .remRemove(key: "k1", id: addPayload.id, readback: .fired, stop: false, delivered: false, andThen: nil), fold: f)
        CountdownEffects.recordResult(&consumedLocal, result: .removed(.fired, fired: false, rang: false), byOp: true)
        #expect(consumedLocal.rem == .consumed)

        // Stored +5 made request early -> owedAtOnce returns .early even inside the due window.
        let extendedFold = Self.fold(endServerMs: Self.nowMs + 300_000)
        let earlyReq = Self.request(fireWallMs: Self.wallMs + 1_000, endServerMs: Self.nowMs + 1_000, dueOpen: true)
        let earlyInput = CountdownKeyInput(key: "k1", fold: extendedFold, local: CountdownLocalState(rem: .armed), pendingRequest: earlyReq)
        #expect(CountdownEffects.owedAtOnce(earlyInput, ctx, Self.cfg, reach: .pending) == CountdownAtOnce(key: "k1", why: .early, request: true, row: false))

        // Hide with .hide reach takes an in-flight unredacted add even with no pending request yet.
        let hideInput = CountdownKeyInput(
            key: "k1",
            fold: Self.fold(isHidden: true),
            inFlightNotifications: CountdownInFlightNotifications(hasAddInFlight: true, hasUnredactedAddInFlight: true)
        )
        #expect(CountdownEffects.owedAtOnce(hideInput, ctx, Self.cfg, reach: .hide) == CountdownAtOnce(key: "k1", why: .words, request: true, row: false))

        // Late grace: replace at now + 2 s when room remains; pastGrace when now + 2 s reaches end + grace.
        let lateFold = Self.fold(endServerMs: Self.nowMs - 10_000)
        let lateReq = Self.request(fireWallMs: Self.wallMs + 20_000, endServerMs: lateFold.endServerMs)
        let lateInput = CountdownKeyInput(key: "k1", fold: lateFold, local: CountdownLocalState(rem: .armed), pendingRequest: lateReq)
        let dLate = CountdownEffects.desired(lateInput, ctx, totalLiveCards: 0, Self.cfg)
        #expect(dLate.request == .ring(redacted: false, late: true))
        if case .begin(.remRemove(_, _, .fired, false, false, let next?), rule: let rule)? =
            CountdownEffects.reminderStep(lateInput, dLate, ctx, Self.cfg) {
            #expect(rule == CountdownEffectsRule.graceReplace)
            #expect(next.fireServerMs == Self.nowMs + Self.cfg.dueWindowMs)
        } else {
            Issue.record("expected graceReplace")
        }

        let nearGraceEndFold = Self.fold(endServerMs: Self.nowMs - (Self.cfg.lateReminderGraceMs - 1_000))
        let nearGraceReq = Self.request(fireWallMs: Self.wallMs + 500, endServerMs: nearGraceEndFold.endServerMs)
        let nearGraceInput = CountdownKeyInput(key: "k1", fold: nearGraceEndFold, local: CountdownLocalState(rem: .armed), pendingRequest: nearGraceReq)
        let dNearGrace = CountdownEffects.desired(nearGraceInput, ctx, totalLiveCards: 0, Self.cfg)
        #expect(
            CountdownEffects.reminderStep(nearGraceInput, dNearGrace, ctx, Self.cfg)
                == .begin(
                    .remRemove(key: "k1", id: nearGraceReq.id, readback: .consumed, stop: false, delivered: true, andThen: nil),
                    rule: CountdownEffectsRule.pastGrace
                )
        )
    }

    /// Pins §13.4 step 3 card end order (`13.4#8end`, `13.4#3`, `13.4#14`, `13.4.unverifiedEnded`)
    /// and `Reducer.swift` `SenderPhone` rules (provisional card without reminder, `senderLeft`
    /// permanently disabling sender effects).
    @Test func cardEndOrderAndSenderSpecialization() {
        let ctx = Self.context(drainsCompleted: 3)

        // Row 8: unmatched pushed card kept while drainsCompleted == seenDrain, ended once > seenDrain.
        let stray = Self.card(id: "stray", isPushed: true)
        var strayLocal = CountdownLocalState()
        strayLocal.seenDrainByCardID[stray.id] = 3
        #expect(CountdownEffects.desired(CountdownKeyInput(key: "k1", fold: nil, local: strayLocal, liveCards: [stray]), ctx, totalLiveCards: 1, Self.cfg).ends.isEmpty)
        let afterDrain = Self.context(drainsCompleted: 4)
        #expect(
            CountdownEffects.desired(CountdownKeyInput(key: "k1", fold: nil, local: strayLocal, liveCards: [stray]), afterDrain, totalLiveCards: 1, Self.cfg).ends
                == [CountdownDesired.CardEnd(id: stray.id, rule: CountdownEffectsRule.cardUnmatchedEnded)]
        )

        // Row 3 (local under pushed) & Row 14 (second pushed by card id order).
        let pFirst = Self.card(id: "p-z", isPushed: true)
        let pSecond = Self.card(id: "p-a", isPushed: true)
        let localCard = Self.card(id: "l-1", isPushed: false)
        var dupLocal = CountdownLocalState()
        dupLocal.seenCardIDs = [pFirst.id, pSecond.id]
        dupLocal.verifiedCardIDs = [localCard.id]
        let dDup = CountdownEffects.desired(
            CountdownKeyInput(key: "k1", fold: Self.fold(), local: dupLocal, liveCards: [pFirst, pSecond, localCard]),
            ctx, totalLiveCards: 3, Self.cfg
        )
        #expect(dDup.ends == [
            CountdownDesired.CardEnd(id: localCard.id, rule: CountdownEffectsRule.cardLocalUnderPushed),
            CountdownDesired.CardEnd(id: pFirst.id, rule: CountdownEffectsRule.cardSecondPushed),
        ])

        // Unverified local card ended (§13.4 Stamps).
        let dUnverified = CountdownEffects.desired(
            CountdownKeyInput(key: "k1", fold: Self.fold(), liveCards: [localCard]),
            ctx, totalLiveCards: 1, Self.cfg
        )
        #expect(dUnverified.ends == [CountdownDesired.CardEnd(id: localCard.id, rule: CountdownEffectsRule.cardUnverifiedEnded)])

        // Sender provisional countdown: card starts, reminder never arms, record has no answer buttons.
        let provFold = Self.fold(isMine: true, provisional: true, effectiveAnswer: nil, selectionAnswer: nil)
        let provInput = CountdownKeyInput(key: "k1", fold: provFold)
        let dProv = CountdownEffects.desired(provInput, ctx, totalLiveCards: 0, Self.cfg)
        #expect(dProv.add == false)
        #expect(dProv.start == true)
        #expect(CountdownEffects.computeRecord(provFold, ctx, rev: 1).buttons == false)

        // Sender who left: permanently loses wants and cardKept (P16, R40).
        let leftFold = Self.fold(isMine: true, senderLeft: true, effectiveAnswer: nil, selectionAnswer: nil)
        #expect(CountdownEffects.wants(leftFold, CountdownLocalState(), ctx) == false)
        #expect(CountdownEffects.cardKept(CountdownKeyInput(key: "k1", fold: leftFold), pushed: false, ctx, Self.cfg) == false)
    }

    /// Pins Step A fix (a) (`Effects.swift` lines 203–208): rows 3 and 14 sort cards by card id
    /// (`local.first`, `pushed[1]`), never by first-seen order. Fails on the old seen-order code.
    @Test func rows3And14UseModelCardIDOrder() {
        let ctx = Self.context()
        let pZ = Self.card(id: "p-z", isPushed: true)
        let pA = Self.card(id: "p-a", isPushed: true)
        let lB = Self.card(id: "l-b", isPushed: false)
        let lA = Self.card(id: "l-a", isPushed: false)

        // Seen order puts p-z before p-a and l-b before l-a; model order keeps p-a and ends l-a + p-z.
        var local = CountdownLocalState()
        local.seenCardIDs = [pZ.id, pA.id, lB.id, lA.id]
        local.verifiedCardIDs = [lB.id, lA.id]
        let d = CountdownEffects.desired(
            CountdownKeyInput(key: "k1", fold: Self.fold(), local: local, liveCards: [pZ, lB, pA, lA]),
            ctx, totalLiveCards: 4, Self.cfg
        )
        #expect(d.ends == [
            CountdownDesired.CardEnd(id: lA.id, rule: CountdownEffectsRule.cardLocalUnderPushed),
            CountdownDesired.CardEnd(id: pZ.id, rule: CountdownEffectsRule.cardSecondPushed),
        ])

        // Three pushed cards: only pushed[1] by id ("p-b") is emitted this step (model `pushed[1]`).
        let pC = Self.card(id: "p-c", isPushed: true)
        let pB = Self.card(id: "p-b", isPushed: true)
        let dThree = CountdownEffects.desired(
            CountdownKeyInput(key: "k1", fold: Self.fold(), liveCards: [pC, pB, pA]),
            ctx, totalLiveCards: 3, Self.cfg
        )
        #expect(dThree.ends == [
            CountdownDesired.CardEnd(id: pB.id, rule: CountdownEffectsRule.cardSecondPushed),
        ])
    }

    /// Pins Step A fix (b) (`Effects.swift` lines 169–170): `n >= end + grace` (`pastGrace`) is
    /// checked before `!w` (`notHeld`) with no extra `held` guard. Fails on the old `held`-guarded code.
    @Test func pastGraceCheckedBeforeNotHeldWithoutHeldGuard() {
        let ctx = Self.context()

        // Non-held fold already at end + grace -> .pastGrace (not .notHeld).
        let unheldPastGrace = Self.fold(endServerMs: Self.nowMs - Self.cfg.lateReminderGraceMs, held: false)
        let dPast = CountdownEffects.desired(
            CountdownKeyInput(key: "k1", fold: unheldPastGrace),
            ctx, totalLiveCards: 0, Self.cfg
        )
        #expect(dPast.request == .none(.pastGrace, atOnce: false))

        // Non-held fold still within grace -> .notHeld.
        let unheldInGrace = Self.fold(endServerMs: Self.nowMs, held: false)
        let dInGrace = CountdownEffects.desired(
            CountdownKeyInput(key: "k1", fold: unheldInGrace),
            ctx, totalLiveCards: 0, Self.cfg
        )
        #expect(dInGrace.request == .none(.notHeld, atOnce: false))

        // No fold at all -> .notHeld.
        let dNil = CountdownEffects.desired(
            CountdownKeyInput(key: "k1", fold: nil),
            ctx, totalLiveCards: 0, Self.cfg
        )
        #expect(dNil.request == .none(.notHeld, atOnce: false))
    }
}
