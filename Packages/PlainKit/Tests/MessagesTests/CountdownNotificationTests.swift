import Foundation
@testable import Messages
import MessagesCore
import Testing
import UserNotifications

/// Countdowns in notifications (docs/research/chat-timer-plan.md §5.2, §14 S13, S14, L1, §14.8 R1):
/// the buttons, the time left, and the extension's remove-only rule.
@Suite struct CountdownNotificationTests {
    static let conversation = ID16(hi: 9, lo: 9)
    static let sender = ID16(hi: 1, lo: 1)

    static func pendingReminder(key: String, sender: ID16 = sender, seq: UInt64 = 10, end: UInt64 = 2_000_000) -> UNNotificationRequest {
        let c = UNMutableNotificationContent()
        c.userInfo = [
            NotificationChoices.conversationKey: conversation.uuidString, CountdownNotifications.keyKey: key,
            CountdownNotifications.senderKey: sender.uuidString, CountdownNotifications.seqKey: NSNumber(value: seq),
            CountdownNotifications.endKey: NSNumber(value: end),
        ]
        return UNNotificationRequest(
            identifier: CountdownNotifications.reminderID(key), content: c, trigger: UNTimeIntervalNotificationTrigger(timeInterval: 600, repeats: false)
        )
    }

    /// Now, and a moment after the reminders above would fire.
    static var now: UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }
    static var afterFire: UInt64 { now + 700_000 }

    static func plan(_ countdown: CountdownPush) -> NotificationPlan {
        var p = NotificationPlan(title: "Ana", body: "x", subtitle: nil, sound: true, passive: false)
        p.conversation = conversation
        p.countdown = countdown
        return p
    }

    /// R1: a cancel removes only its own countdown's reminder, from the same sender in the same
    /// chat, with a higher seq, before the stored end.
    @Test func cancelRemovesOnlyMatching() {
        let pending = [Self.pendingReminder(key: "k1"), Self.pendingReminder(key: "k2")]
        let cancel = Self.plan(.change(targetKey: "k1", sender: Self.sender, seq: 11, isCancel: true))
        #expect(CountdownNotifications.removals(for: cancel, pending: pending, nowMs: Self.now) == [CountdownNotifications.reminderID("k1")])
        // An extension never removes.
        let extend = Self.plan(.change(targetKey: "k1", sender: Self.sender, seq: 11, isCancel: false))
        #expect(CountdownNotifications.removals(for: extend, pending: pending, nowMs: Self.now).isEmpty)
        // Someone else's "cancel", an older seq, or one that arrives after the end: nothing.
        let other = Self.plan(.change(targetKey: "k1", sender: ID16(hi: 2, lo: 2), seq: 11, isCancel: true))
        #expect(CountdownNotifications.removals(for: other, pending: pending, nowMs: Self.now).isEmpty)
        let older = Self.plan(.change(targetKey: "k1", sender: Self.sender, seq: 9, isCancel: true))
        #expect(CountdownNotifications.removals(for: older, pending: pending, nowMs: Self.now).isEmpty)
        #expect(CountdownNotifications.removals(for: cancel, pending: pending, nowMs: Self.afterFire).isEmpty)
        // A reminder missing what the check needs is never removed.
        let bare = UNNotificationRequest(identifier: CountdownNotifications.reminderID("k1"), content: UNNotificationContent(), trigger: nil)
        #expect(CountdownNotifications.removals(for: cancel, pending: [bare], nowMs: Self.now).isEmpty)
    }

    /// L1: a newer countdown of the same sender in the same chat removes the older's reminder.
    @Test func replacementRemovesOnlyOlder() {
        let pending = [Self.pendingReminder(key: "old", seq: 10)]
        let newer = Self.plan(.countdown(key: "new", durationS: 600, senderTs: 1, sender: Self.sender, seq: 12))
        #expect(CountdownNotifications.removals(for: newer, pending: pending, nowMs: Self.now) == [CountdownNotifications.reminderID("old")])
        let earlier = Self.plan(.countdown(key: "new", durationS: 600, senderTs: 1, sender: Self.sender, seq: 9))
        #expect(CountdownNotifications.removals(for: earlier, pending: pending, nowMs: Self.now).isEmpty)
        let someoneElse = Self.plan(.countdown(key: "new", durationS: 600, senderTs: 1, sender: ID16(hi: 3, lo: 3), seq: 12))
        #expect(CountdownNotifications.removals(for: someoneElse, pending: pending, nowMs: Self.now).isEmpty)
    }

    /// S13: In, Late, Can't answer without opening Plain (`options: []`), as Reply does.
    @Test func categoryButtonsOptions() {
        let category = CountdownNotifications.categories.first { $0.identifier == CountdownNotifications.category }
        #expect(category?.actions.map(\.identifier) == [CountdownNotifications.answerIn, CountdownNotifications.answerLate, CountdownNotifications.answerOut])
        #expect(category?.actions.allSatisfy { $0.options.isEmpty } == true)
        #expect(CountdownNotifications.answer(forAction: CountdownNotifications.answerLate) == .late)
        // The sender's Nudge opens Plain.
        let mine = CountdownNotifications.categories.first { $0.identifier == CountdownNotifications.senderReminderCategory }
        #expect(mine?.actions.first?.options.contains(.foreground) == true)
    }

    /// The buttons and "10 min" only while it runs by the sender's clock; the key always.
    @Test func decorateOnlyWhileRunning() {
        let running = UNMutableNotificationContent()
        let now = Self.now
        CountdownNotifications.decorate(running, plan: Self.plan(.countdown(key: "k", durationS: 600, senderTs: now, sender: Self.sender, seq: 3)), nowMs: now)
        #expect(running.categoryIdentifier == CountdownNotifications.category)
        #expect(running.subtitle == "10 min")
        let ended = UNMutableNotificationContent()
        ended.categoryIdentifier = NotificationChoices.category
        CountdownNotifications.decorate(ended, plan: Self.plan(.countdown(key: "k", durationS: 600, senderTs: 1, sender: Self.sender, seq: 3)), nowMs: now)
        #expect(ended.categoryIdentifier == NotificationChoices.category)
        #expect(ended.userInfo[CountdownNotifications.keyKey] as? String == "k")
    }

    /// S14: the generic row carries no countdown buttons.
    @Test func fallbackHasNoButtons() {
        #expect(NotificationPlan.generic.countdown == nil)
    }

    @Test func timeLeftWords() {
        #expect(CountdownWords.left(ms: 30_000) == "Less than a minute")
        #expect(CountdownWords.left(ms: 600_000) == "10 min")
        #expect(CountdownWords.left(ms: 3_600_000) == "1 hr")
        #expect(CountdownWords.left(ms: 3_900_000) == "1 hr 5 min")
    }
}
