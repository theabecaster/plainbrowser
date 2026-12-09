#if os(iOS)
import BrowserCore
import Foundation
import MessagesCore
import PerfSignposts
import UserNotifications

/// The reminders at zero on this phone (chat-timer-plan §13.3): reads the countdowns, plans with
/// `CountdownReminderPlanner`, and makes the notification center hold exactly that. Only the app
/// schedules; it runs after a queue drain, at launch, at foreground and at a time change (R2, R21).
@MainActor
public enum CountdownReminders {
    /// Called after every pass: the app's Live Activities follow the same inputs.
    public static var passed: (@MainActor () -> Void)?

    /// Returns the seconds to the next zero or settle of a countdown here, when one more pass is due.
    @discardableResult
    static func reconcile(service: MessagesService, center: UNUserNotificationCenter, openConversation: String? = nil) async -> Double? {
        let inputs = await service.countdownReminderInputs()
        let pendingRequests = await center.pendingNotificationRequests()
        let pending = Set(pendingRequests.map(\.identifier).filter { $0.hasPrefix(CountdownNotifications.reminderPrefix) })
        var deliveredBodies = [String: String]()
        for n in await center.deliveredNotifications() where n.request.identifier.hasPrefix(CountdownNotifications.reminderPrefix) {
            deliveredBodies[n.request.identifier] = n.request.content.body
        }
        let delivered = Set(deliveredBodies.keys)
        defer { passed?() }
        // Nothing to do and nothing held: the common case costs one read.
        guard !inputs.isEmpty || !pending.isEmpty || !delivered.isEmpty else { return nil }
        let wall = UInt64(max(0, Date().timeIntervalSince1970 * 1000))
        let now = ServerTime.shared.now(wallMs: wall)
        let plan = CountdownReminderPlanner.plan(
            inputs, serverNowMs: now, pending: pending, delivered: delivered, openConversation: openConversation, deliveredBodies: deliveredBodies
        )
        let next = CountdownReminderPlanner.nextBoundary(inputs, serverNowMs: now).map { Double($0) / 1000 }
        if !plan.removePending.isEmpty { center.removePendingNotificationRequests(withIdentifiers: plan.removePending) }
        if !plan.removeDelivered.isEmpty { center.removeDeliveredNotifications(withIdentifiers: plan.removeDelivered) }
        var armed = [String: UInt64]()
        let held = Dictionary(pendingRequests.map { ($0.identifier, $0) }, uniquingKeysWith: { a, _ in a })
        let nowDate = Date()
        for reminder in plan.schedule {
            // One already set for the same moment and words stays as it is: setting it again each
            // pass would push a last-second reminder later (Neon review B #5).
            if let existing = held[reminder.id],
               let fire = (existing.trigger as? UNTimeIntervalNotificationTrigger)?.nextTriggerDate(),
               abs(fire.timeIntervalSince(nowDate) - Double(reminder.inMs) / 1000) < 2,
               existing.content.body == reminder.body, existing.content.subtitle == reminder.subtitle, existing.content.title == reminder.title {
                armed[reminder.key] = reminder.endServerMs
                continue
            }
            do {
                try await center.add(request(reminder))
                armed[reminder.key] = reminder.endServerMs
                Signposts.signposter.emitEvent(Signposts.messagesCountdownReminder, "armed")
            } catch {
                // Notifications off (S1): nothing is scheduled and nothing asks.
            }
        }
        let cleared = plan.removePending.map { String($0.dropFirst(CountdownNotifications.reminderPrefix.count)) }
        if !armed.isEmpty || !cleared.isEmpty || !plan.consumed.isEmpty || !plan.suppressed.isEmpty {
            await service.noteCountdownReminders(armed: armed, cleared: cleared, consumed: plan.consumed, suppressed: plan.suppressed)
        }
        return next
    }

    /// A reminder (§4.2, §5.2): Time Sensitive, in its chat's thread, with what the extension
    /// checks before it removes one (§14.8 R1).
    static func request(_ r: CountdownReminder) -> UNNotificationRequest {
        let c = UNMutableNotificationContent()
        c.title = r.title
        c.subtitle = r.subtitle
        c.body = r.body
        c.sound = .default
        c.interruptionLevel = .timeSensitive
        c.categoryIdentifier = r.isMine ? CountdownNotifications.senderReminderCategory : CountdownNotifications.reminderCategory
        if let thread = r.thread { c.threadIdentifier = thread }
        c.userInfo = [
            NotificationChoices.conversationKey: r.conversationID,
            CountdownNotifications.keyKey: r.key,
            CountdownNotifications.senderKey: r.sender,
            CountdownNotifications.seqKey: NSNumber(value: r.seq),
            CountdownNotifications.endKey: NSNumber(value: r.endServerMs),
        ]
        let seconds = max(1, Double(r.inMs) / 1000)
        return UNNotificationRequest(identifier: r.id, content: c, trigger: UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false))
    }
}
#endif
