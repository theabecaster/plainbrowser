import Foundation
@testable import Messages
import MessagesCore
import Testing

/// The reminder and Live Activity planners (docs/research/chat-timer-plan.md §13.3, §13.4, §14,
/// §14.8): pure functions of the countdowns, server now and what the notification center holds.
@Suite struct CountdownReminderTests {
    static let now: UInt64 = 10_000_000

    static func input(
        _ key: String = "k1", answer: CountdownAnswer? = .going, mine: Bool = false, phase: CountdownReminderInput.Phase = .running,
        endIn: Int64 = 600_000, member: Bool = true, blocked: Bool = false, armed: Bool = false, consumed: Bool = false,
        suppressed: Bool = false, dismissed: Bool = false, hidden: Bool = false, group: Bool = false
    ) -> CountdownReminderInput {
        var i = CountdownReminderInput(
            key: key, conversationID: "c1", thread: "t1", title: group ? "Game night" : "Ana", senderName: "Ana", isGroup: group,
            label: "I'm on", isHidden: hidden, isMine: mine, myAnswer: answer, phase: phase, endServerMs: UInt64(Int64(now) + endIn),
            sender: "s1", seq: 7, goingNames: ["Leo"], member: member, senderBlocked: blocked, armed: armed, consumed: consumed,
            suppressed: suppressed, dismissed: dismissed
        )
        i.messageID = "m-" + key
        i.startServerMs = now - 60_000
        return i
    }

    static func plan(_ inputs: [CountdownReminderInput], pending: Set<String> = [], delivered: Set<String> = []) -> CountdownReminderPlanner.Plan {
        CountdownReminderPlanner.plan(inputs, serverNowMs: now, pending: pending, delivered: delivered)
    }

    static let id = CountdownNotifications.reminderID("k1")

    /// §13.3: In or Late asks for the reminder; Can't and none do not; the sender always.
    @Test func predicates() {
        #expect(Self.plan([Self.input(answer: .going)]).schedule.map(\.key) == ["k1"])
        #expect(Self.plan([Self.input(answer: .late)]).schedule.map(\.key) == ["k1"])
        #expect(Self.plan([Self.input(answer: .out)]).schedule.isEmpty)
        #expect(Self.plan([Self.input(answer: nil)]).schedule.isEmpty)
        #expect(Self.plan([Self.input(answer: nil, mine: true)]).schedule.map(\.key) == ["k1"])
        // Stopped, ended, blocked, left: nothing.
        #expect(Self.plan([Self.input(phase: .stopped)]).schedule.isEmpty)
        #expect(Self.plan([Self.input(phase: .ended, endIn: -1)]).schedule.isEmpty)
        #expect(Self.plan([Self.input(blocked: true)]).schedule.isEmpty)
        #expect(Self.plan([Self.input(member: false)]).schedule.isEmpty)
    }

    /// T2: the interval is from server time to the server end, whatever the phone's clock says.
    @Test func reminderUsesServerTime() {
        let r = Self.plan([Self.input(endIn: 90_000)]).schedule.first
        #expect(r?.inMs == 90_000)
        #expect(r?.endServerMs == Self.now + 90_000)
    }

    /// T8, R26: arming needs 5 s left; an armed one is kept with less.
    @Test func minimumLead() {
        #expect(Self.plan([Self.input(endIn: 4_000)]).schedule.isEmpty)
        #expect(Self.plan([Self.input(endIn: 4_000, armed: true)], pending: [Self.id]).schedule.map(\.key) == ["k1"])
    }

    @Test func leadOnlyForArming() {
        let p = Self.plan([Self.input(endIn: 2_000, armed: true)], pending: [Self.id])
        #expect(p.removePending.isEmpty)
    }

    /// R3, T9, G8: armed and gone without Plain removing it is consumed, never armed again, even
    /// if a late extension makes it run.
    @Test func vanishedReminderConsumed() {
        let p = Self.plan([Self.input(armed: true)], pending: [])
        #expect(p.consumed == ["k1"])
        #expect(p.schedule.isEmpty)
    }

    @Test func firedNeverRearmed() {
        let p = Self.plan([Self.input(endIn: 300_000, consumed: true)])
        #expect(p.schedule.isEmpty)
    }

    /// R10: stored after its end then extended: armed again (it never fired here).
    @Test func lateStoredThenExtended() {
        #expect(Self.plan([Self.input(endIn: 120_000)]).schedule.map(\.key) == ["k1"])
    }

    /// R4, R28: a leave or a block suppresses; suppressed stays off until a tap clears it.
    @Test func leaveRemoves() {
        let p = Self.plan([Self.input(member: false)], pending: [Self.id], delivered: [])
        #expect(p.removePending == [Self.id])
        #expect(p.suppressed == ["k1"])
    }

    @Test func blockRemoves() {
        let p = Self.plan([Self.input(blocked: true)], pending: [Self.id])
        #expect(p.removePending == [Self.id])
        #expect(p.suppressed == ["k1"])
    }

    @Test func rejoinNeedsNewAnswer() {
        #expect(Self.plan([Self.input(suppressed: true)]).schedule.isEmpty)
    }

    /// R5, P8: mute is not an input: what was asked for stays.
    @Test func muteKeepsAskedReminder() {
        #expect(Self.plan([Self.input()]).schedule.count == 1)
    }

    /// P1: every device of the sender is remindable.
    @Test func senderAllDevicesRemindable() {
        let r = Self.plan([Self.input(answer: nil, mine: true, group: true)]).schedule.first
        #expect(r?.isMine == true)
        #expect(r?.subtitle == "Now · Leo in")
    }

    /// T17, R16: unsent or cancelled: the pending one and a delivered one go.
    @Test func unsendRemoves() {
        let p = Self.plan([Self.input(phase: .stopped)], pending: [Self.id], delivered: [])
        #expect(p.removePending == [Self.id])
    }

    @Test func deliveredRowRemoved() {
        let p = Self.plan([Self.input(answer: .out)], pending: [Self.id], delivered: [Self.id])
        #expect(p.removePending == [Self.id])
        #expect(p.removeDelivered == [Self.id])
        // A fired one (consumed) of a countdown that stopped: its row goes.
        let q = Self.plan([Self.input(phase: .stopped, consumed: true)], delivered: [Self.id])
        #expect(q.removeDelivered == [Self.id])
        // A fired one that simply ended stays until settle.
        let r = Self.plan([Self.input(phase: .ended, endIn: -60_000, consumed: true)], delivered: [Self.id])
        #expect(r.removeDelivered.isEmpty)
    }

    /// S21: at most the budget, the soonest ends.
    @Test func reminderBudget() {
        let inputs = (0..<30).map { Self.input("k\($0)", endIn: Int64(600_000 + $0 * 1000)) }
        let p = Self.plan(inputs)
        #expect(p.schedule.count == CountdownChoices.reminderBudget)
        #expect(p.schedule.first?.key == "k0")
    }

    /// R17: a hidden message's reminder never shows its words.
    /// Code review 8: a reminder whose countdown left the inputs (a deleted chat or message) goes.
    @Test func orphansRemoved() {
        let p = Self.plan([], pending: [Self.id], delivered: [Self.id])
        #expect(p.removePending == [Self.id])
        #expect(p.removeDelivered == [Self.id])
    }

    /// Code review 10, R26: an armed one still pending across zero is kept.
    @Test func armedKeptAcrossZero() {
        let p = Self.plan([Self.input(phase: .ended, endIn: -500, armed: true)], pending: [Self.id])
        #expect(p.removePending.isEmpty)
        #expect(p.schedule.isEmpty)
    }

    /// Code review 9: a fired one's row goes at Hide and at a block.
    @Test func consumedRowFollowsPrivacy() {
        #expect(Self.plan([Self.input(consumed: true, hidden: true)], delivered: [Self.id]).removeDelivered == [Self.id])
        #expect(Self.plan([Self.input(blocked: true, consumed: true)], delivered: [Self.id]).removeDelivered == [Self.id])
    }

    @Test func hiddenRedacts() {
        let r = Self.plan([Self.input(hidden: true, group: true)]).schedule.first
        #expect(r?.body == "Ana: Countdown")
        #expect(r?.body.contains("I'm on") == false)
    }

    /// P16, R27: the sender who leaves: removed and suppressed for good (a sender cannot answer).
    @Test func senderLeaves() {
        let p = Self.plan([Self.input(answer: nil, mine: true, member: false)], pending: [Self.id])
        #expect(p.removePending == [Self.id])
        #expect(p.suppressed == ["k1"])
    }

    /// P11: signed out, the engine has no countdowns: every reminder of the namespace goes.
    @Test func signOutRemovesAll() {
        let p = Self.plan([], pending: [Self.id, CountdownNotifications.reminderID("k2")], delivered: [Self.id])
        #expect(Set(p.removePending) == [Self.id, CountdownNotifications.reminderID("k2")])
        #expect(p.removeDelivered == [Self.id])
    }

    /// V7, R17: a card's words only with Show Previews Always and a message not hidden.
    @Test func lockScreenRedaction() {
        #expect(CountdownActivityPlanner.showsWords(previewsAlways: true, isHidden: false))
        #expect(!CountdownActivityPlanner.showsWords(previewsAlways: false, isHidden: false))
        #expect(!CountdownActivityPlanner.showsWords(previewsAlways: true, isHidden: true))
    }

    /// V5: nothing about a countdown is logged: the countdown sources write no log line.
    @Test func countdownLogsCarryNoFields() throws {
        let sources = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Sources").standardizedFileURL
        let files = [
            "MessagesCore/Countdown.swift", "MessagesCore/ServerClock.swift", "Messages/Engine/MessagesEngine+Countdown.swift",
            "Messages/Engine/ServerTime.swift", "Messages/Notifications/CountdownNotifications.swift", "Messages/Notifications/CountdownReminders.swift",
            "Messages/Notifications/CountdownReminderPlanner.swift",
            "Messages/Countdowns/CountdownEffectsTypes.swift", "Messages/Countdowns/CountdownEffects.swift",
            "Messages/Countdowns/CountdownEffectPorts.swift", "Messages/Countdowns/SystemNotificationCenter.swift",
            "Messages/Countdowns/CountdownEffectLock.swift", "Messages/Countdowns/CountdownEffectsRunner.swift",
            "Messages/Countdowns/CountdownAccountTag.swift",
            "Messages/Countdowns/CountdownLocalStore.swift", "Messages/Countdowns/CountdownAccountEffectsStore.swift",
            "Messages/Countdowns/SystemCountdownRecordStore.swift", "Messages/Countdowns/EngineCountdownFacts.swift",
            "PlainShared/CountdownActivity.swift",
            "../../../Plain/SystemActivityKit.swift",
        ]
        for file in files {
            let text = try String(contentsOf: sources.appending(path: file), encoding: .utf8)
            for needle in ["print(", "Logger(", "os_log(", "NSLog(", ".log("] {
                #expect(!text.contains(needle), "\(file) logs (\(needle))")
            }
        }
    }

    // MARK: Live Activities

    static func cards(_ inputs: [CountdownReminderInput], live: Set<String> = [], canStart: Bool = true) -> (show: [String], end: [String]) {
        let p = CountdownActivityPlanner.plan(inputs, serverNowMs: now, live: live, canStart: canStart)
        return (p.show.map(\.input.key), p.end)
    }

    /// L2, R9: two at most, running by soonest end, ahead of "Now" ones; the rest end.
    @Test func activityCapSoonestFirst() {
        let inputs = [
            Self.input("a", endIn: 900_000), Self.input("b", endIn: 300_000), Self.input("c", endIn: 600_000),
            Self.input("d", phase: .ended, endIn: -60_000),
        ]
        let p = Self.cards(inputs, live: ["a", "d"])
        #expect(p.show == ["b", "c"])
        #expect(p.end == ["a", "d"])
    }

    /// R6: an unanswered person never gets a local card; Can't never.
    @Test func unansweredNeverStartsLocally() {
        #expect(Self.cards([Self.input(answer: nil)]).show.isEmpty)
        #expect(Self.cards([Self.input(answer: .out)]).show.isEmpty)
        #expect(Self.cards([Self.input(answer: .late)]).show == ["k1"])
    }

    /// T8: a new card needs 30 s; one showing stays to settle.
    @Test func activityMinimumLead() {
        #expect(Self.cards([Self.input(endIn: 20_000)]).show.isEmpty)
        #expect(Self.cards([Self.input(endIn: 20_000)], live: ["k1"]).show == ["k1"])
    }

    /// R8: dismissed by the person: never again; gone otherwise: may start again.
    @Test func goneIsNotDismissed() {
        #expect(Self.cards([Self.input(dismissed: true)]).show.isEmpty)
        #expect(Self.cards([Self.input(dismissed: false)]).show == ["k1"])
    }

    /// A card starts only in the foreground with Live Activities on (S2).
    @Test func activitiesOffSkips() {
        #expect(Self.cards([Self.input()], canStart: false).show.isEmpty)
    }

    /// Settle: 15 minutes after zero the card goes.
    @Test func settleEndsTheCard() {
        let past = Self.input(phase: .ended, endIn: -Int64(CountdownChoices.settleSeconds) * 1000 - 1)
        #expect(Self.cards([past], live: ["k1"]).end == ["k1"])
    }

    /// Code review B2 #13: an own countdown not yet accepted shows a card, never arms a reminder.
    @Test func provisionalCardNoReminder() {
        var i = Self.input(answer: nil, mine: true)
        i.provisional = true
        #expect(Self.plan([i]).schedule.isEmpty)
        #expect(Self.cards([i]).show == ["k1"])
    }

    /// Code review B2 #10: a delivered reminder whose words changed (an edit after zero) goes.
    @Test func editedDeliveredGoes() {
        let i = Self.input(phase: .ended, endIn: -1000)
        let same = CountdownReminderPlanner.plan([i], serverNowMs: Self.now, pending: [], delivered: [Self.id], deliveredBodies: [Self.id: "I'm on"])
        #expect(same.removeDelivered.isEmpty)
        let edited = CountdownReminderPlanner.plan([i], serverNowMs: Self.now, pending: [], delivered: [Self.id], deliveredBodies: [Self.id: "I'm in"])
        #expect(edited.removeDelivered == [Self.id])
    }

    /// Code review B2 #11: one more pass at the next zero, then at settle.
    @Test func nextBoundary() {
        #expect(CountdownReminderPlanner.nextBoundary([Self.input(endIn: 600_000)], serverNowMs: Self.now) == 600_000)
        let ended = Self.input(phase: .ended, endIn: -1000)
        #expect(CountdownReminderPlanner.nextBoundary([ended], serverNowMs: Self.now) == UInt64(CountdownChoices.settleSeconds) * 1000 - 1000)
        #expect(CountdownReminderPlanner.nextBoundary([], serverNowMs: Self.now) == nil)
    }

    /// Tier B: a pushed card stays for In, Late or no answer; Can't ends it (§14.8 R18).
    @Test func pushedCardKeptUnlessCant() {
        let none = Self.input(answer: nil)
        #expect(CountdownActivityPlanner.plan([none], serverNowMs: Self.now, live: ["k1"], canStart: false, pushed: ["k1"]).show.count == 1)
        let out = Self.input(answer: .out)
        #expect(CountdownActivityPlanner.plan([out], serverNowMs: Self.now, live: ["k1"], canStart: false, pushed: ["k1"]).end == ["k1"])
    }

    /// Code review C1 #6: muting ends an unanswered pushed card; In keeps it.
    @Test func mutedEndsUnansweredPushedCard() {
        var none = Self.input(answer: nil)
        none.muted = true
        #expect(CountdownActivityPlanner.plan([none], serverNowMs: Self.now, live: ["k1"], canStart: false, pushed: ["k1"]).end == ["k1"])
        var going = Self.input(answer: .going)
        going.muted = true
        #expect(CountdownActivityPlanner.plan([going], serverNowMs: Self.now, live: ["k1"], canStart: false, pushed: ["k1"]).show.count == 1)
    }
}
