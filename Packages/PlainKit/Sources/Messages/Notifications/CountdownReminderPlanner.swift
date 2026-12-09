import Foundation
import MessagesCore

/// One countdown as the reminder and Live Activity planners see it (chat-timer-plan §13.3, §13.4,
/// §14.8 R18): the shared state read against server time, and this phone's facts.
public struct CountdownReminderInput: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case running
        /// Past zero by the clock, not cancelled.
        case ended
        /// Cancelled, replaced or unsent.
        case stopped
    }

    public var key: String
    public var conversationID: String
    /// The countdown message's client id (a card's button answers it).
    public var messageID: String = ""
    /// When it started (the countdown message's server time), ms: the card's ring.
    public var startServerMs: UInt64 = 0
    /// The chat's push ref: the reminder sits in the chat's thread.
    public var thread: String?
    /// The chat's name (a group's, else the sender's).
    public var title: String
    public var senderName: String
    public var isGroup: Bool
    /// The message's words, without the line old builds read.
    public var label: String
    public var isHidden: Bool
    public var isMine: Bool
    public var myAnswer: CountdownAnswer?
    public var phase: Phase
    public var endServerMs: UInt64
    public var sender: String
    public var seq: UInt64
    /// Who said In (the sender's reminder names them).
    public var goingNames: [String]
    /// This account is in the chat (not left, removed, deleted).
    public var member: Bool
    public var senderBlocked: Bool
    /// The local record (§13.3): armed by the app, consumed, suppressed by a leave or a block,
    /// the card swiped away.
    public var armed: Bool
    public var consumed: Bool
    public var suppressed: Bool
    public var dismissed: Bool

    public init(
        key: String, conversationID: String, thread: String?, title: String, senderName: String, isGroup: Bool, label: String, isHidden: Bool,
        isMine: Bool, myAnswer: CountdownAnswer?, phase: Phase, endServerMs: UInt64, sender: String, seq: UInt64, goingNames: [String],
        member: Bool, senderBlocked: Bool, armed: Bool, consumed: Bool, suppressed: Bool, dismissed: Bool
    ) {
        self.key = key
        self.conversationID = conversationID
        self.thread = thread
        self.title = title
        self.senderName = senderName
        self.isGroup = isGroup
        self.label = label
        self.isHidden = isHidden
        self.isMine = isMine
        self.myAnswer = myAnswer
        self.phase = phase
        self.endServerMs = endServerMs
        self.sender = sender
        self.seq = seq
        self.goingNames = goingNames
        self.member = member
        self.senderBlocked = senderBlocked
        self.armed = armed
        self.consumed = consumed
        self.suppressed = suppressed
        self.dismissed = dismissed
    }

    /// Asked for a reminder: In or Late, or the sender (§13.3).
    var asked: Bool { isMine || (myAnswer?.asksForReminder ?? false) }
    /// Nothing about this phone or person stops it (§14.8 R18), time aside.
    var allowed: Bool { member && !senderBlocked && !suppressed }
}

/// A reminder to schedule: identifier, when (ms from now), and what it says.
public struct CountdownReminder: Equatable, Sendable {
    public var id: String
    public var key: String
    public var inMs: UInt64
    public var title: String
    public var subtitle: String
    public var body: String
    public var isMine: Bool
    public var conversationID: String
    public var thread: String?
    public var sender: String
    public var seq: UInt64
    public var endServerMs: UInt64
}

/// The reminders this phone should hold (chat-timer-plan §13.3, §14.8 R3, R16, R18, R26): a pure
/// function of the inputs, server now, and what the notification center holds.
public enum CountdownReminderPlanner {
    public struct Plan: Equatable, Sendable {
        /// Schedule or replace these.
        public var schedule: [CountdownReminder] = []
        /// Remove these pending requests (Plain's own removal).
        public var removePending: [String] = []
        /// Remove these delivered rows.
        public var removeDelivered: [String] = []
        /// Vanished while armed: consumed, never armed again (R3).
        public var consumed: [String] = []
        /// A leave or a block took them: suppressed until a tap here (R4, R28).
        public var suppressed: [String] = []
    }

    public static func plan(
        _ inputs: [CountdownReminderInput], serverNowMs now: UInt64, pending: Set<String>, delivered: Set<String>, openConversation: String? = nil
    ) -> Plan {
        var plan = Plan()
        var wanted: [(CountdownReminderInput, Bool)] = []
        for input in inputs {
            let id = CountdownNotifications.reminderID(input.key)
            let isPending = pending.contains(id)
            // R3: armed by Plain and gone without Plain removing it: fired, or the extension, or iOS.
            if input.armed, !isPending, !input.consumed {
                plan.consumed.append(input.key)
                // A delivered one stays until the chat opens or settle (R26).
                if openConversation == input.conversationID, delivered.contains(id) { plan.removeDelivered.append(id) }
                continue
            }
            if input.consumed {
                if delivered.contains(id), openConversation == input.conversationID || input.phase != .ended || input.endServerMs + settle <= now {
                    plan.removeDelivered.append(id)
                }
                continue
            }
            // R4: a leave or a block suppresses what was asked, until a tap here.
            if input.asked, !input.suppressed, !input.member || input.senderBlocked { plan.suppressed.append(input.key) }
            let remindable = input.asked && input.allowed && input.phase == .running && input.endServerMs > now
            if remindable {
                // R26: the lead time only decides arming; an armed one is kept.
                let lead = input.endServerMs - now
                if isPending || lead >= CountdownChoices.reminderMinLeadMs { wanted.append((input, isPending)) }
            } else if isPending {
                plan.removePending.append(id)
                if delivered.contains(id) { plan.removeDelivered.append(id) }
            } else if delivered.contains(id), input.phase == .stopped || !input.allowed || !input.asked {
                plan.removeDelivered.append(id)
            }
        }
        // S21: the soonest ends within the budget; the rest wait (or go).
        let sorted = wanted.sorted { ($0.0.endServerMs, $0.0.key) < ($1.0.endServerMs, $1.0.key) }
        for (index, (input, isPending)) in sorted.enumerated() {
            let id = CountdownNotifications.reminderID(input.key)
            guard index < CountdownChoices.reminderBudget else {
                if isPending { plan.removePending.append(id) }
                continue
            }
            plan.schedule.append(reminder(input, now: now))
        }
        return plan
    }

    static let settle = UInt64(CountdownChoices.settleSeconds) * 1000

    /// What a reminder says (§4.2): "Abe: I'm on", "Now"; the sender's "Now · Ana, Leo in". A
    /// hidden message never shows its words (R17); iOS applies Show Previews to the rest.
    static func reminder(_ input: CountdownReminderInput, now: UInt64) -> CountdownReminder {
        let words = input.isHidden ? CountdownWords.countdown : input.label
        let body = input.isGroup && !input.isMine ? input.senderName + ": " + words : words
        return CountdownReminder(
            id: CountdownNotifications.reminderID(input.key), key: input.key, inMs: input.endServerMs > now ? input.endServerMs - now : 0,
            title: input.title, subtitle: input.isMine ? CountdownWords.senderNow(names: input.goingNames) : CountdownWords.now, body: body,
            isMine: input.isMine, conversationID: input.conversationID, thread: input.thread, sender: input.sender, seq: input.seq,
            endServerMs: input.endServerMs
        )
    }
}

/// The Live Activities this phone should show (chat-timer-plan §13.4, §14.8 R6, R8, R9, R18): at
/// most `CountdownChoices.maxActivities`, running ones by soonest end (ties by key) ahead of "Now"
/// cards before settle. Pure; the app applies it.
public enum CountdownActivityPlanner {
    public struct Card: Equatable, Sendable {
        public var input: CountdownReminderInput
        /// Zero passed: the card says "Now".
        public var isNow: Bool
    }

    /// - Parameters:
    ///   - live: the keys that have a card now (local or pushed).
    ///   - canStart: Plain is in the foreground and Live Activities are on (a card starts only then).
    public static func plan(_ inputs: [CountdownReminderInput], serverNowMs now: UInt64, live: Set<String>, canStart: Bool) -> (show: [Card], end: [String]) {
        let settle = UInt64(CountdownChoices.settleSeconds) * 1000
        var candidates: [Card] = []
        for input in inputs where input.allowed && input.asked && input.phase != .stopped && !input.dismissed {
            let running = input.phase == .running && input.endServerMs > now
            let beforeSettle = input.endServerMs + settle > now
            guard running || beforeSettle else { continue }
            // A new card needs time to be worth it; one already showing stays until settle.
            if !live.contains(input.key) {
                guard canStart, running, input.endServerMs - now >= CountdownChoices.activityMinLeadMs else { continue }
            }
            candidates.append(Card(input: input, isNow: !running))
        }
        let ranked = candidates.sorted {
            if $0.isNow != $1.isNow { return !$0.isNow }
            return ($0.input.endServerMs, $0.input.key) < ($1.input.endServerMs, $1.input.key)
        }
        let show = Array(ranked.prefix(CountdownChoices.maxActivities))
        let shown = Set(show.map(\.input.key))
        return (show, live.subtracting(shown).sorted())
    }
}
