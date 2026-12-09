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

    static func reconcile(service: MessagesService, center: UNUserNotificationCenter, openConversation: String? = nil) async {
        let inputs = await service.countdownReminderInputs()
        let pendingRequests = await center.pendingNotificationRequests()
        let pending = Set(pendingRequests.map(\.identifier).filter { $0.hasPrefix(CountdownNotifications.reminderPrefix) })
        let delivered = Set(await center.deliveredNotifications().map(\.request.identifier).filter {
            $0.hasPrefix(CountdownNotifications.reminderPrefix)
        })
        defer { passed?() }
        // Nothing to do and nothing held: the common case costs one read.
        guard !inputs.isEmpty || !pending.isEmpty || !delivered.isEmpty else { return }
        let wall = UInt64(max(0, Date().timeIntervalSince1970 * 1000))
        let plan = CountdownReminderPlanner.plan(
            inputs, serverNowMs: ServerTime.shared.now(wallMs: wall), pending: pending, delivered: delivered, openConversation: openConversation
        )
        if !plan.removePending.isEmpty { center.removePendingNotificationRequests(withIdentifiers: plan.removePending) }
        if !plan.removeDelivered.isEmpty { center.removeDeliveredNotifications(withIdentifiers: plan.removeDelivered) }
        var armed = [String: UInt64]()
        for reminder in plan.schedule {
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
