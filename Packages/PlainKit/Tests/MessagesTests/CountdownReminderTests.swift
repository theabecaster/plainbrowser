import Foundation
@testable import Messages
import MessagesCore
import Testing

/// The `CountdownEffects` decision core: lead times, the reminder budget, room for cards, privacy,
/// delivered rows and swiped cards.
@Suite struct CountdownReminderTests {
    static let now: UInt64 = 10_000_000
    static let account = "acctA"
    static let cfg = CountdownEffectsConfig.default
    static let id = CountdownNotifications.reminderID(accountTag: account, key: "k1")

    static func ctx(
        signedInAccountTag: String? = account,
        serverNowMs: UInt64? = now,
        wallNowMs: UInt64 = now,
        bootSession: Int64 = 1,
        isForeground: Bool = true,
        notifAuth: Bool = true,
        laAuth: Bool = true,
        showPreviewsAlways: Bool = true,
        openConversationID: String? = nil
    ) -> CountdownPhoneContext {
        CountdownPhoneContext(
            signedInAccountTag: signedInAccountTag,
            signOutOpenForAccountTag: nil,
            serverNowMs: serverNowMs,
            wallNowMs: wallNowMs,
            bootSession: bootSession,
            isForeground: isForeground,
            unlocked: true,
            notifAuth: notifAuth,
            laAuth: laAuth,
            showPreviewsAlways: showPreviewsAlways,
            startRefused: false,
            readLc: 0,
            fullReadLc: 0,
            nextLc: 1,
            openConversationID: openConversationID
        )
    }

    static func fold(
        _ key: String = "k1",
        answer: CountdownAnswer? = .going,
        mine: Bool = false,
        state: CountdownFoldSnapshot.State = .running,
        endIn: Int64 = 600_000,
        member: Bool = true,
        blocked: Bool = false,
        suppressed: Bool = false,
        hidden: Bool = false,
        group: Bool = false,
        provisional: Bool = false,
        muted: Bool = false,
        label: String = "I'm on",
        goingNames: [String] = ["Leo"]
    ) -> CountdownFoldSnapshot {
        let endServerMs = UInt64(max(0, Int64(now) + endIn))
        return CountdownFoldSnapshot(
            key: key,
            conversationID: "c1",
            messageID: "m-" + key,
            thread: "t1",
            title: group ? "Game night" : "Ana",
            senderName: "Ana",
            senderAccountID: "s1",
            isGroup: group,
            label: label,
            seq: 7,
            startServerMs: now - 60_000,
            endServerMs: endServerMs,
            state: state,
            held: true,
            void: false,
            member: member,
            deleted: false,
            isMine: mine,
            provisional: provisional,
            senderLeft: mine && !member,
            goingNames: goingNames,
            isHidden: hidden,
            isMuted: muted,
            senderBlocked: blocked,
            historyIncomplete: false,
            orderState: .synthetic(held: true, state: state, endServerMs: endServerMs, answer: answer, suppressed: suppressed)
        )
    }

    static func pending(
        key: String = "k1",
        accountTag: String? = account,
        endServerMs: UInt64 = now + 600_000,
        fireWallMs: UInt64? = nil,
        redacted: Bool = false,
        dueOpen: Bool = false,
        title: String = "Ana",
        subtitle: String = "Now",
        body: String = "I'm on"
    ) -> CountdownRequestSnapshot {
        let reqID = accountTag.map { CountdownNotifications.reminderID(accountTag: $0, key: key) }
            ?? (CountdownNotifications.reminderPrefix + key)
        return CountdownRequestSnapshot(
            id: reqID,
            key: key,
            accountTag: accountTag,
            fireWallMs: fireWallMs ?? endServerMs,
            endServerMs: endServerMs,
            redacted: redacted,
            dueOpen: dueOpen,
            title: title,
            subtitle: subtitle,
            body: body
        )
    }

    static func delivered(
        key: String = "k1",
        accountTag: String? = account,
        words: CountdownWordsVisibility = .full,
        endServerMs: UInt64 = now - 1_000,
        body: String = "I'm on"
    ) -> CountdownDeliveredRowSnapshot {
        let rowID = accountTag.map { CountdownNotifications.reminderID(accountTag: $0, key: key) }
            ?? (CountdownNotifications.reminderPrefix + key)
        return CountdownDeliveredRowSnapshot(
            id: rowID,
            key: key,
            accountTag: accountTag,
            words: words,
            endServerMs: endServerMs,
            body: body
        )
    }

    static func liveCard(
        id: String = "card-k1",
        key: String = "k1",
        accountTag: String? = account,
        isPushed: Bool = false,
        endServerMs: UInt64 = now + 600_000,
        zero: Bool = false
    ) -> CountdownCardSnapshot {
        CountdownCardSnapshot(
            id: id,
            key: key,
            accountTag: accountTag,
            isPushed: isPushed,
            content: CountdownCardContent(endServerMs: endServerMs, zero: zero, stamp: 100),
            appliedStamp: 100,
            staleWallMs: endServerMs,
            drawn: nil,
            drawnWallMs: nil,
            isStaleAtDraw: false
        )
    }

    static func remAddPayload(for input: CountdownKeyInput, ctx: CountdownPhoneContext = ctx()) -> CountdownReminderPayload? {
        let d = CountdownEffects.desired(input, ctx, totalLiveCards: 0, cfg)
        guard let work = CountdownEffects.reminderStep(input, d, ctx, cfg),
              case .begin(.remAdd(let payload), _) = work
        else { return nil }
        return payload
    }

    @Test func predicates() {
        #expect(Self.remAddPayload(for: CountdownKeyInput(key: "k1", fold: Self.fold(answer: .going)))?.key == "k1")
        #expect(Self.remAddPayload(for: CountdownKeyInput(key: "k1", fold: Self.fold(answer: .late)))?.key == "k1")
        #expect(Self.remAddPayload(for: CountdownKeyInput(key: "k1", fold: Self.fold(answer: .out))) == nil)
        #expect(Self.remAddPayload(for: CountdownKeyInput(key: "k1", fold: Self.fold(answer: nil))) == nil)
        #expect(Self.remAddPayload(for: CountdownKeyInput(key: "k1", fold: Self.fold(answer: nil, mine: true)))?.key == "k1")
        #expect(Self.remAddPayload(for: CountdownKeyInput(key: "k1", fold: Self.fold(state: .cancelled))) == nil)
        #expect(Self.remAddPayload(for: CountdownKeyInput(key: "k1", fold: Self.fold(endIn: -1))) == nil)
        #expect(Self.remAddPayload(for: CountdownKeyInput(key: "k1", fold: Self.fold(blocked: true))) == nil)
        #expect(Self.remAddPayload(for: CountdownKeyInput(key: "k1", fold: Self.fold(member: false))) == nil)
    }

    @Test func reminderUsesServerTime() {
        let f = Self.fold(endIn: 90_000)
        let skewedCtx = Self.ctx(serverNowMs: Self.now, wallNowMs: Self.now + 3_600_000)
        let payload = Self.remAddPayload(for: CountdownKeyInput(key: "k1", fold: f), ctx: skewedCtx)
        #expect(payload?.intervalSeconds == 90.0)
        #expect(payload?.endServerMs == Self.now + 90_000)
    }

    /// Arming needs 5 s left; an armed one is kept with less.
    @Test func minimumLead() {
        let f = Self.fold(endIn: 4_000)
        let fresh = CountdownKeyInput(key: "k1", fold: f)
        #expect(CountdownEffects.armable(fresh, Self.ctx(), Self.cfg) == false)
        #expect(Self.remAddPayload(for: fresh) == nil)

        var armedLocal = CountdownLocalState()
        armedLocal.rem = .armed
        armedLocal.remFireServerMs = f.endServerMs
        let armed = CountdownKeyInput(
            key: "k1", fold: f, local: armedLocal,
            pendingRequest: Self.pending(endServerMs: f.endServerMs)
        )
        let d = CountdownEffects.desired(armed, Self.ctx(), totalLiveCards: 0, Self.cfg)
        #expect(d.request == .ring(redacted: false, late: false))
        #expect(CountdownEffects.reminderStep(armed, d, Self.ctx(), Self.cfg) == nil)
    }

    @Test func leadOnlyForArming() {
        let f = Self.fold(endIn: 2_000)
        var armedLocal = CountdownLocalState()
        armedLocal.rem = .armed
        armedLocal.remFireServerMs = f.endServerMs
        let armed = CountdownKeyInput(
            key: "k1", fold: f, local: armedLocal,
            pendingRequest: Self.pending(endServerMs: f.endServerMs, dueOpen: true)
        )
        let d = CountdownEffects.desired(armed, Self.ctx(), totalLiveCards: 0, Self.cfg)
        #expect(d.request == .ring(redacted: false, late: false))
        #expect(CountdownEffects.reminderStep(armed, d, Self.ctx(), Self.cfg) == nil)
    }

    /// Even if a late extension makes it run.
    @Test func vanishedReminderConsumed() {
        let f = Self.fold()
        var armedLocal = CountdownLocalState()
        armedLocal.rem = .armed
        armedLocal.remFireServerMs = f.endServerMs
        let input = CountdownKeyInput(key: "k1", fold: f, local: armedLocal, pendingRequest: nil)
        let reconciled = CountdownEffects.reconciled(input, Self.ctx())
        #expect(reconciled.local.rem == .consumed)

        let after = CountdownKeyInput(key: "k1", fold: f, local: reconciled.local)
        #expect(Self.remAddPayload(for: after) == nil)
    }

    @Test func firedNeverRearmed() {
        var consumedLocal = CountdownLocalState()
        consumedLocal.rem = .consumed
        let input = CountdownKeyInput(key: "k1", fold: Self.fold(endIn: 300_000), local: consumedLocal)
        #expect(Self.remAddPayload(for: input) == nil)
    }

    /// It never fired here.
    @Test func lateStoredThenExtended() {
        let input = CountdownKeyInput(key: "k1", fold: Self.fold(endIn: 120_000))
        #expect(Self.remAddPayload(for: input)?.key == "k1")
    }

    /// Off until a tap clears it.
    @Test func leaveRemoves() {
        let f = Self.fold(member: false)
        var local = CountdownLocalState()
        local.rem = .armed
        local.remFireServerMs = f.endServerMs
        let input = CountdownKeyInput(key: "k1", fold: f, local: local, pendingRequest: Self.pending(endServerMs: f.endServerMs))
        let work = CountdownEffects.effectWork(input, Self.ctx(), totalLiveCards: 0, Self.cfg, scope: .atOnce, reach: .owned)
        if case .now(let atOnce)? = work {
            #expect(atOnce.request == true && atOnce.why == .wantsEnded)
        } else {
            Issue.record("Expected immediate at-once removal on leave")
        }
    }

    @Test func blockRemoves() {
        let f = Self.fold(blocked: true)
        var local = CountdownLocalState()
        local.rem = .armed
        local.remFireServerMs = f.endServerMs
        let input = CountdownKeyInput(key: "k1", fold: f, local: local, pendingRequest: Self.pending(endServerMs: f.endServerMs))
        let work = CountdownEffects.effectWork(input, Self.ctx(), totalLiveCards: 0, Self.cfg, scope: .atOnce, reach: .owned)
        if case .now(let atOnce)? = work {
            #expect(atOnce.request == true && atOnce.why == .wantsEnded)
        } else {
            Issue.record("Expected immediate at-once removal on block")
        }
    }

    @Test func rejoinNeedsNewAnswer() {
        let input = CountdownKeyInput(key: "k1", fold: Self.fold(suppressed: true))
        #expect(Self.remAddPayload(for: input) == nil)
    }

    @Test func muteKeepsAskedReminder() {
        let input = CountdownKeyInput(key: "k1", fold: Self.fold(muted: true))
        #expect(Self.remAddPayload(for: input)?.key == "k1")
    }

    /// With the names of who is going in the subtitle.
    @Test func senderAllDevicesRemindable() {
        let input = CountdownKeyInput(key: "k1", fold: Self.fold(answer: nil, mine: true, group: true, goingNames: ["Leo"]))
        let payload = Self.remAddPayload(for: input)
        #expect(payload?.isMine == true)
        #expect(payload?.subtitle == "Now · Leo in")
    }

    /// In DMs and groups alike.
    @Test func senderReminderReadsAsYours() {
        let dmMine = Self.remAddPayload(for: CountdownKeyInput(key: "k1", fold: Self.fold(answer: nil, mine: true, group: false)))
        #expect(dmMine?.body == "You: I'm on")

        let groupMine = Self.remAddPayload(for: CountdownKeyInput(key: "k1", fold: Self.fold(answer: nil, mine: true, group: true)))
        #expect(groupMine?.body == "You: I'm on")

        let dmMineRedacted = Self.remAddPayload(for: CountdownKeyInput(key: "k1", fold: Self.fold(answer: nil, mine: true, hidden: true, group: false)))
        #expect(dmMineRedacted?.body == "You: Countdown")

        let groupMineRedacted = Self.remAddPayload(for: CountdownKeyInput(key: "k1", fold: Self.fold(answer: nil, mine: true, hidden: true, group: true)))
        #expect(groupMineRedacted?.body == "You: Countdown")

        let groupRecipient = Self.remAddPayload(for: CountdownKeyInput(key: "k1", fold: Self.fold(group: true)))
        #expect(groupRecipient?.body == "Ana: I'm on")

        let dmRecipient = Self.remAddPayload(for: CountdownKeyInput(key: "k1", fold: Self.fold(group: false)))
        #expect(dmRecipient?.body == "I'm on")
    }

    @Test func senderReminderFiresOnce() {
        let past = Self.fold(answer: nil, mine: true, endIn: -1_000)
        var armedLocal = CountdownLocalState()
        armedLocal.rem = .armed
        armedLocal.remFireServerMs = past.endServerMs
        let fired = CountdownKeyInput(
            key: "k1",
            fold: past,
            local: armedLocal,
            pendingRequest: nil,
            deliveredRow: Self.delivered()
        )
        let reconciled = CountdownEffects.reconciled(fired, Self.ctx())
        #expect(reconciled.local.rem == .consumed)

        let afterReconcile = CountdownKeyInput(
            key: "k1",
            fold: past,
            local: reconciled.local,
            pendingRequest: nil,
            deliveredRow: Self.delivered()
        )
        #expect(Self.remAddPayload(for: afterReconcile) == nil)
        #expect(CountdownEffects.desired(afterReconcile, Self.ctx(), totalLiveCards: 0, Self.cfg).add == false)

        let future = Self.fold(answer: nil, mine: true, endIn: 300_000)
        var consumedLocal = CountdownLocalState()
        consumedLocal.rem = .consumed
        let futureConsumed = CountdownKeyInput(key: "k1", fold: future, local: consumedLocal)
        #expect(Self.remAddPayload(for: futureConsumed) == nil)
        #expect(CountdownEffects.desired(futureConsumed, Self.ctx(), totalLiveCards: 0, Self.cfg).add == false)
    }

    @Test func unsendRemoves() {
        let f = Self.fold(state: .unsent)
        var local = CountdownLocalState()
        local.rem = .armed
        local.remFireServerMs = f.endServerMs
        let input = CountdownKeyInput(key: "k1", fold: f, local: local, pendingRequest: Self.pending(endServerMs: f.endServerMs))
        let d = CountdownEffects.desired(input, Self.ctx(), totalLiveCards: 0, Self.cfg)
        #expect(d.request == .none(.wantsEnded, atOnce: true))
    }

    @Test func deliveredRowRemoved() {
        let outFold = Self.fold(answer: .out)
        let outInput = CountdownKeyInput(
            key: "k1", fold: outFold,
            pendingRequest: Self.pending(endServerMs: outFold.endServerMs),
            deliveredRow: Self.delivered(endServerMs: outFold.endServerMs)
        )
        let outDesired = CountdownEffects.desired(outInput, Self.ctx(), totalLiveCards: 0, Self.cfg)
        #expect(outDesired.request == .none(.wantsEnded, atOnce: true))
        #expect(outDesired.rowGoesRule != nil)

        var consumedLocal = CountdownLocalState()
        consumedLocal.rem = .consumed
        let stoppedInput = CountdownKeyInput(
            key: "k1", fold: Self.fold(state: .cancelled), local: consumedLocal,
            deliveredRow: Self.delivered()
        )
        #expect(CountdownEffects.desired(stoppedInput, Self.ctx(), totalLiveCards: 0, Self.cfg).rowGoesRule != nil)

        let endedFold = Self.fold(endIn: -60_000)
        let endedInput = CountdownKeyInput(
            key: "k1", fold: endedFold, local: consumedLocal,
            deliveredRow: Self.delivered(endServerMs: endedFold.endServerMs, body: "I'm on")
        )
        #expect(CountdownEffects.desired(endedInput, Self.ctx(), totalLiveCards: 0, Self.cfg).rowGoesRule == nil)
    }

    /// Ranked by the soonest end.
    @Test func reminderBudget() {
        let inputs = (0..<30).map { i in
            CountdownKeyInput(key: "k\(i)", fold: Self.fold("k\(i)", endIn: Int64(600_000 + i * 1_000)))
        }
        let allowed = CountdownEffects.reminderBudgetAllowedKeys(inputs, Self.ctx(), Self.cfg)
        #expect(allowed.count == CountdownChoices.reminderBudget)
        #expect(allowed.contains("k0"))
        #expect(allowed.contains("k19"))
        #expect(!allowed.contains("k20"))
        #expect(!allowed.contains("k29"))
    }

    /// Its chat or message was deleted.
    @Test func orphansRemoved() {
        let orphanPending = CountdownKeyInput(
            key: "k1", fold: nil,
            pendingRequest: Self.pending()
        )
        let dPending = CountdownEffects.desired(orphanPending, Self.ctx(), totalLiveCards: 0, Self.cfg)
        #expect(dPending.request == .none(.notHeld, atOnce: false))
        #expect(dPending.rowGoesRule == nil)

        let orphanDelivered = CountdownKeyInput(
            key: "k1", fold: nil,
            deliveredRow: Self.delivered()
        )
        let dDelivered = CountdownEffects.desired(orphanDelivered, Self.ctx(), totalLiveCards: 0, Self.cfg)
        #expect(dDelivered.rowGoesRule == CountdownEffectsRule.rowRemoved)

        // The request goes as `.rang`, not as `.notHeld`.
        let orphanRung = CountdownKeyInput(
            key: "k1", fold: nil,
            pendingRequest: Self.pending(),
            deliveredRow: Self.delivered()
        )
        let dRung = CountdownEffects.desired(orphanRung, Self.ctx(), totalLiveCards: 0, Self.cfg)
        #expect(dRung.request == .none(.rang, atOnce: true))
        #expect(dRung.rowGoesRule == CountdownEffectsRule.rowRemoved)
    }

    /// Within the grace.
    @Test func armedKeptAcrossZero() {
        let f = Self.fold(endIn: -500)
        var local = CountdownLocalState()
        local.rem = .armed
        local.remFireServerMs = f.endServerMs
        let input = CountdownKeyInput(
            key: "k1", fold: f, local: local,
            pendingRequest: Self.pending(endServerMs: f.endServerMs, dueOpen: true)
        )
        let d = CountdownEffects.desired(input, Self.ctx(), totalLiveCards: 0, Self.cfg)
        #expect(d.request == .ring(redacted: false, late: true))
        #expect(d.add == false)
    }

    /// At Hide only if its words show.
    @Test func consumedRowFollowsPrivacy() {
        var consumedLocal = CountdownLocalState()
        consumedLocal.rem = .consumed
        let hiddenInput = CountdownKeyInput(
            key: "k1", fold: Self.fold(hidden: true), local: consumedLocal,
            deliveredRow: Self.delivered(words: .full)
        )
        #expect(CountdownEffects.desired(hiddenInput, Self.ctx(), totalLiveCards: 0, Self.cfg).rowGoesRule != nil)

        let blockedInput = CountdownKeyInput(
            key: "k1", fold: Self.fold(blocked: true), local: consumedLocal,
            deliveredRow: Self.delivered(words: .full)
        )
        #expect(CountdownEffects.desired(blockedInput, Self.ctx(), totalLiveCards: 0, Self.cfg).rowGoesRule != nil)
    }

    @Test func hiddenRedacts() {
        let input = CountdownKeyInput(key: "k1", fold: Self.fold(hidden: true, group: true))
        let payload = Self.remAddPayload(for: input)
        #expect(payload?.redacted == true)
        #expect(payload?.body == "Ana: Countdown")
        #expect(payload?.body.contains("I'm on") == false)
    }

    @Test func senderLeaves() {
        let f = Self.fold(answer: nil, mine: true, member: false)
        var local = CountdownLocalState()
        local.rem = .armed
        local.remFireServerMs = f.endServerMs
        let input = CountdownKeyInput(key: "k1", fold: f, local: local, pendingRequest: Self.pending(endServerMs: f.endServerMs))
        let d = CountdownEffects.desired(input, Self.ctx(), totalLiveCards: 0, Self.cfg)
        #expect(d.request == .none(.wantsEnded, atOnce: true))
        #expect(d.add == false)
    }

    @Test func signOutRemovesAll() {
        let signedOut = Self.ctx(signedInAccountTag: nil)
        let tagged = CountdownKeyInput(
            key: "k1", fold: nil,
            pendingRequest: Self.pending(key: "k1", accountTag: Self.account),
            deliveredRow: Self.delivered(key: "k1", accountTag: Self.account)
        )
        let d1 = CountdownEffects.desired(tagged, signedOut, totalLiveCards: 0, Self.cfg)
        #expect(d1.request == .none(.notSignedIn, atOnce: false))
        #expect(d1.rowGoesRule == CountdownEffectsRule.signOutRowRemoved)

        let legacy = CountdownKeyInput(
            key: "k2", fold: nil,
            pendingRequest: Self.pending(key: "k2", accountTag: nil),
            deliveredRow: Self.delivered(key: "k2", accountTag: nil)
        )
        let d2 = CountdownEffects.desired(legacy, signedOut, totalLiveCards: 0, Self.cfg)
        #expect(d2.request == .none(.notSignedIn, atOnce: false))
        #expect(d2.rowGoesRule == CountdownEffectsRule.signOutRowRemoved)
    }

    /// Only with Show Previews Always and a message not hidden.
    @Test func lockScreenRedaction() {
        let visible = CountdownEffects.computeRecord(Self.fold(hidden: false), Self.ctx(showPreviewsAlways: true), rev: 1)
        #expect(visible.words == .full && visible.label == "I'm on" && visible.senderName == "Ana")

        let noPreviews = CountdownEffects.computeRecord(Self.fold(hidden: false), Self.ctx(showPreviewsAlways: false), rev: 1)
        #expect(noPreviews.words == .redacted && noPreviews.label == nil && noPreviews.senderName == nil)

        let hidden = CountdownEffects.computeRecord(Self.fold(hidden: true), Self.ctx(showPreviewsAlways: true), rev: 1)
        #expect(hidden.words == .redacted && hidden.label == nil && hidden.senderName == nil)
    }

    /// The countdown sources must write no log line.
    @Test func countdownLogsCarryNoFields() throws {
        let sources = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Sources").standardizedFileURL
        let files = [
            "MessagesCore/Countdown.swift", "MessagesCore/ServerClock.swift", "Messages/Engine/MessagesEngine+Countdown.swift",
            "Messages/Engine/ServerTime.swift", "Messages/Notifications/CountdownNotifications.swift",
            "Messages/Countdowns/CountdownEffectsTypes.swift", "Messages/Countdowns/CountdownEffects.swift",
            "Messages/Countdowns/CountdownEffectPorts.swift", "Messages/Countdowns/SystemNotificationCenter.swift",
            "Messages/Countdowns/CountdownEffectLock.swift", "Messages/Countdowns/CountdownEffectsRunner.swift",
            "Messages/Countdowns/CountdownAccountTag.swift",
            "Messages/Countdowns/CountdownLocalStore.swift", "Messages/Countdowns/CountdownAccountEffectsStore.swift",
            "Messages/Countdowns/CountdownIntakeJournal.swift", "Messages/Countdowns/CountdownOrder.swift",
            "Messages/Countdowns/CountdownActionStore.swift",
            "Messages/Countdowns/SystemCountdownRecordStore.swift", "Messages/Countdowns/EngineCountdownFacts.swift",
            "PlainShared/CountdownActivity.swift",
            "../../../Plain/SystemActivityKit.swift",
            "../../../Plain/CountdownActivities.swift",
        ]
        for file in files {
            let text = try String(contentsOf: sources.appending(path: file), encoding: .utf8)
            for needle in ["print(", "Logger(", "os_log(", "NSLog(", ".log("] {
                #expect(!text.contains(needle), "\(file) logs (\(needle))")
            }
        }
    }

    // MARK: Live Activities

    /// With more than two live, the local card that ends last goes; a pushed card is never evicted.
    @Test func activityCapSoonestFirst() {
        let fA = Self.fold("a", endIn: 900_000)
        let fB = Self.fold("b", endIn: 300_000)
        let fC = Self.fold("c", endIn: 600_000)
        let fD = Self.fold("d", endIn: -60_000)

        let noneLive = [
            CountdownKeyInput(key: "a", fold: fA),
            CountdownKeyInput(key: "b", fold: fB),
            CountdownKeyInput(key: "c", fold: fC),
            CountdownKeyInput(key: "d", fold: fD),
        ]
        #expect(CountdownEffects.cardStartOrder(noneLive, Self.ctx(), Self.cfg) == ["b", "c"])

        let threeLive = [
            CountdownKeyInput(key: "a", fold: fA, liveCards: [Self.liveCard(id: "c-a", key: "a", endServerMs: fA.endServerMs)]),
            CountdownKeyInput(key: "b", fold: fB, liveCards: [Self.liveCard(id: "c-b", key: "b", endServerMs: fB.endServerMs)]),
            CountdownKeyInput(key: "c", fold: fC, liveCards: [Self.liveCard(id: "c-c", key: "c", endServerMs: fC.endServerMs)]),
        ]
        let evict = CountdownEffects.cardRoomEviction(threeLive, Self.ctx(), Self.cfg)
        #expect(evict?.key == "a" && evict?.cardID == "c-a")

        let threePushed = [
            CountdownKeyInput(key: "a", fold: fA, liveCards: [Self.liveCard(id: "p-a", key: "a", isPushed: true, endServerMs: fA.endServerMs)]),
            CountdownKeyInput(key: "b", fold: fB, liveCards: [Self.liveCard(id: "p-b", key: "b", isPushed: true, endServerMs: fB.endServerMs)]),
            CountdownKeyInput(key: "c", fold: fC, liveCards: [Self.liveCard(id: "p-c", key: "c", isPushed: true, endServerMs: fC.endServerMs)]),
        ]
        #expect(CountdownEffects.cardRoomEviction(threePushed, Self.ctx(), Self.cfg) == nil)
    }

    @Test func unansweredNeverStartsLocally() {
        #expect(CountdownEffects.cardStartable(CountdownKeyInput(key: "k1", fold: Self.fold(answer: nil)), totalLiveCards: 0, Self.ctx(), Self.cfg) == false)
        #expect(CountdownEffects.cardStartable(CountdownKeyInput(key: "k1", fold: Self.fold(answer: .out)), totalLiveCards: 0, Self.ctx(), Self.cfg) == false)
        #expect(CountdownEffects.cardStartable(CountdownKeyInput(key: "k1", fold: Self.fold(answer: .late)), totalLiveCards: 0, Self.ctx(), Self.cfg) == true)
    }

    /// A new card needs 30 s; one already showing stays until it settles.
    @Test func activityMinimumLead() {
        let fBelowLead = Self.fold(endIn: 20_000)
        let freshBelowLead = CountdownKeyInput(key: "k1", fold: fBelowLead)
        #expect(CountdownEffects.cardStartable(freshBelowLead, totalLiveCards: 0, Self.ctx(), Self.cfg) == false)

        let fEnoughLead = Self.fold(endIn: Int64(Self.cfg.minLeadCardMs))
        let freshEnoughLead = CountdownKeyInput(key: "k1", fold: fEnoughLead)
        #expect(CountdownEffects.cardStartable(freshEnoughLead, totalLiveCards: 0, Self.ctx(), Self.cfg) == true)

        let verifiedLocal = CountdownLocalState(verifiedCardIDs: ["card-k1"])
        let verifiedBelowLead = CountdownKeyInput(
            key: "k1", fold: fBelowLead, local: verifiedLocal,
            liveCards: [Self.liveCard(endServerMs: fBelowLead.endServerMs)]
        )
        #expect(CountdownEffects.desired(verifiedBelowLead, Self.ctx(), totalLiveCards: 1, Self.cfg).ends.isEmpty)

        let verifiedEnoughLead = CountdownKeyInput(
            key: "k1", fold: fEnoughLead, local: verifiedLocal,
            liveCards: [Self.liveCard(endServerMs: fEnoughLead.endServerMs)]
        )
        #expect(CountdownEffects.desired(verifiedEnoughLead, Self.ctx(), totalLiveCards: 1, Self.cfg).ends.isEmpty)

        let unverifiedLive = CountdownKeyInput(
            key: "k1", fold: fBelowLead,
            liveCards: [Self.liveCard(endServerMs: fBelowLead.endServerMs)]
        )
        #expect(
            CountdownEffects.desired(unverifiedLive, Self.ctx(), totalLiveCards: 1, Self.cfg).ends
                == [CountdownDesired.CardEnd(id: "card-k1", rule: CountdownEffectsRule.cardUnverifiedEnded)]
        )
    }

    /// A swiped card stays away only until the next reboot.
    @Test func goneBootSuppressesOnlyWithinSameBoot() {
        let f = Self.fold()
        var seenLocal = CountdownLocalState()
        seenLocal.seenBoot = 1
        seenLocal.seenCardIDs = ["card-k1"]

        let swiped = CountdownKeyInput(key: "k1", fold: f, local: seenLocal, liveCards: [])
        let reconciled = CountdownEffects.reconciled(swiped, Self.ctx(bootSession: 1))
        #expect(reconciled.local.goneBoot == 1)

        let sameBoot = CountdownKeyInput(key: "k1", fold: f, local: reconciled.local)
        #expect(CountdownEffects.cardStartable(sameBoot, totalLiveCards: 0, Self.ctx(bootSession: 1), Self.cfg) == false)

        #expect(CountdownEffects.cardStartable(sameBoot, totalLiveCards: 0, Self.ctx(bootSession: 2), Self.cfg) == true)

        // Plain's own end is no swipe.
        var endingLocal = seenLocal
        endingLocal.endingCardIDs = ["card-k1"]
        let endedByUs = CountdownEffects.reconciled(CountdownKeyInput(key: "k1", fold: f, local: endingLocal, liveCards: []), Self.ctx(bootSession: 1))
        #expect(endedByUs.local.goneBoot == nil)
    }

    @Test func activitiesOffSkips() {
        let input = CountdownKeyInput(key: "k1", fold: Self.fold())
        #expect(CountdownEffects.cardStartable(input, totalLiveCards: 0, Self.ctx(isForeground: false), Self.cfg) == false)
        #expect(CountdownEffects.cardStartable(input, totalLiveCards: 0, Self.ctx(laAuth: false), Self.cfg) == false)
    }

    /// 15 minutes after zero.
    @Test func settleEndsTheCard() {
        let past = Self.fold(endIn: -Int64(CountdownChoices.settleSeconds) * 1_000 - 1)
        let input = CountdownKeyInput(key: "k1", fold: past, liveCards: [Self.liveCard(endServerMs: past.endServerMs, zero: true)])
        let ends = CountdownEffects.desired(input, Self.ctx(), totalLiveCards: 1, Self.cfg).ends
        let endIDs = ends.map { $0.id }
        #expect(endIDs == ["card-k1"])
    }

    /// Not accepted by the server yet.
    @Test func provisionalCardNoReminder() {
        let input = CountdownKeyInput(key: "k1", fold: Self.fold(answer: nil, mine: true, provisional: true))
        #expect(CountdownEffects.armable(input, Self.ctx(), Self.cfg) == false)
        #expect(Self.remAddPayload(for: input) == nil)
        #expect(CountdownEffects.cardStartable(input, totalLiveCards: 0, Self.ctx(), Self.cfg) == true)
    }

    @Test func editedDeliveredGoes() {
        let f = Self.fold(endIn: -1_000, label: "I'm on")
        var local = CountdownLocalState()
        local.rem = .consumed

        let same = CountdownKeyInput(
            key: "k1", fold: f, local: local,
            deliveredRow: Self.delivered(endServerMs: f.endServerMs, body: "I'm on")
        )
        #expect(CountdownEffects.desired(same, Self.ctx(), totalLiveCards: 0, Self.cfg).rowGoesRule == nil)

        let edited = CountdownKeyInput(
            key: "k1", fold: f, local: local,
            deliveredRow: Self.delivered(endServerMs: f.endServerMs, body: "I'm in")
        )
        #expect(CountdownEffects.desired(edited, Self.ctx(), totalLiveCards: 0, Self.cfg).rowGoesRule == CountdownEffectsRule.editDeliveredRowGoes)
    }

    /// Lead, due, zero, grace, settle.
    @Test func nextBoundary() {
        let running = CountdownKeyInput(key: "k1", fold: Self.fold(endIn: 600_000))
        #expect(CountdownEffects.nextBoundaryMs([running], Self.ctx(), Self.cfg) == Self.now + 600_000 - Self.cfg.minLeadCardMs)

        let nearZero = CountdownKeyInput(key: "k1", fold: Self.fold(endIn: 1_000))
        #expect(CountdownEffects.nextBoundaryMs([nearZero], Self.ctx(), Self.cfg) == Self.now + 1_000)

        let justEnded = CountdownKeyInput(key: "k1", fold: Self.fold(endIn: -1_000))
        #expect(CountdownEffects.nextBoundaryMs([justEnded], Self.ctx(), Self.cfg) == Self.now - 1_000 + Self.cfg.lateReminderGraceMs)

        let pastGrace = CountdownKeyInput(key: "k1", fold: Self.fold(endIn: -70_000))
        #expect(CountdownEffects.nextBoundaryMs([pastGrace], Self.ctx(), Self.cfg) == Self.now - 70_000 + Self.cfg.settleAfterMs)

        #expect(CountdownEffects.nextBoundaryMs([], Self.ctx(), Self.cfg) == nil)
    }

    @Test func pushedCardKeptUnlessCant() {
        let none = CountdownKeyInput(key: "k1", fold: Self.fold(answer: nil), liveCards: [Self.liveCard(isPushed: true)])
        #expect(CountdownEffects.desired(none, Self.ctx(isForeground: false), totalLiveCards: 1, Self.cfg).ends.isEmpty)

        let out = CountdownKeyInput(key: "k1", fold: Self.fold(answer: .out), liveCards: [Self.liveCard(isPushed: true)])
        let outEndIDs = CountdownEffects.desired(out, Self.ctx(isForeground: false), totalLiveCards: 1, Self.cfg).ends.map { $0.id }
        #expect(outEndIDs == ["card-k1"])
    }

    @Test func mutedEndsUnansweredPushedCard() {
        let none = CountdownKeyInput(key: "k1", fold: Self.fold(answer: nil, muted: true), liveCards: [Self.liveCard(isPushed: true)])
        let noneEndIDs = CountdownEffects.desired(none, Self.ctx(isForeground: false), totalLiveCards: 1, Self.cfg).ends.map { $0.id }
        #expect(noneEndIDs == ["card-k1"])

        let going = CountdownKeyInput(key: "k1", fold: Self.fold(answer: .going, muted: true), liveCards: [Self.liveCard(isPushed: true)])
        #expect(CountdownEffects.desired(going, Self.ctx(isForeground: false), totalLiveCards: 1, Self.cfg).ends.isEmpty)
    }
}
