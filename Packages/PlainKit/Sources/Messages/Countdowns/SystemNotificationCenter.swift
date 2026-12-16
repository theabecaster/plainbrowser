#if os(iOS)
import BrowserCore
import Foundation
import MessagesCore
import UserNotifications

/// `NotificationCenterLike` adapter over `UNUserNotificationCenter` (build/l2-design-plan.md §3.2;
/// docs/research/chat-timer-plan.md §13.3). Builds Time Sensitive countdown reminder requests with
/// account-tagged identifiers (`countdown.<accountTag>.<key>`) and `plain.cd.redacted`, and parses
/// both account-tagged and legacy 2-part (`countdown.<key>`) identifiers when reading.
public final class SystemNotificationCenter: NotificationCenterLike, @unchecked Sendable {
    /// `userInfo` boolean flag marking a redacted reminder request or delivered row (§13.3, R17).
    public static let redactedKey = CountdownNotifications.redactedKey

    private let center: UNUserNotificationCenter
    private let clock: (any CountdownClockLike)?
    private let dueWindowMs: UInt64

    public init(
        center: UNUserNotificationCenter = .current(),
        clock: (any CountdownClockLike)? = nil,
        dueWindowMs: UInt64 = CountdownChoices.dueWindowMs
    ) {
        self.center = center
        self.clock = clock
        self.dueWindowMs = dueWindowMs
    }

    public func settings() async -> CountdownNotificationSettings {
        let s = await center.notificationSettings()
        let allowed: Bool = switch s.authorizationStatus {
        case .authorized, .provisional, .ephemeral: true
        default: false
        }
        return CountdownNotificationSettings(
            authorizationAllowed: allowed,
            showPreviewsAlways: s.showPreviewsSetting == .always,
            showPreviewsWhenUnlocked: s.showPreviewsSetting == .whenAuthenticated
        )
    }

    public func pendingRequests() async -> [CountdownRequestSnapshot] {
        let requests = await center.pendingNotificationRequests()
        let wallNow = currentWallMs()
        return requests.compactMap { request in
            guard let parsed = CountdownEffects.parseReminderID(request.identifier) else { return nil }
            let content = request.content
            let info = content.userInfo
            let fireWallMs: UInt64
            if let date = (request.trigger as? UNTimeIntervalNotificationTrigger)?.nextTriggerDate() {
                fireWallMs = UInt64(max(0, (date.timeIntervalSince1970 * 1_000.0).rounded()))
            } else {
                fireWallMs = 0
            }
            let endServerMs = (info[CountdownNotifications.endKey] as? NSNumber)?.uint64Value ?? 0
            let redacted = Self.isRedacted(userInfo: info, body: content.body)
            let dueOpen = fireWallMs <= wallNow || fireWallMs - wallNow <= dueWindowMs
            return CountdownRequestSnapshot(
                id: request.identifier,
                key: parsed.key,
                accountTag: parsed.accountTag,
                fireWallMs: fireWallMs,
                endServerMs: endServerMs,
                redacted: redacted,
                dueOpen: dueOpen,
                title: content.title,
                subtitle: content.subtitle,
                body: content.body
            )
        }
    }

    public func deliveredNotifications() async -> [CountdownDeliveredRowSnapshot] {
        let delivered = await center.deliveredNotifications()
        return delivered.compactMap { notification in
            let request = notification.request
            guard let parsed = CountdownEffects.parseReminderID(request.identifier) else { return nil }
            let content = request.content
            let info = content.userInfo
            let endServerMs = (info[CountdownNotifications.endKey] as? NSNumber)?.uint64Value ?? 0
            let redacted = Self.isRedacted(userInfo: info, body: content.body)
            return CountdownDeliveredRowSnapshot(
                id: request.identifier,
                key: parsed.key,
                accountTag: parsed.accountTag,
                words: redacted ? .redacted : .full,
                endServerMs: endServerMs,
                body: content.body
            )
        }
    }

    public func add(_ payload: CountdownReminderPayload) async throws {
        try await center.add(Self.makeRequest(payload))
    }

    public func removePending(identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    public func removeDelivered(identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    public func removeDeliveredCountdownNotifications(forAccountTag accountTag: String) async {
        guard !accountTag.isEmpty, !CountdownAccountEffectsStore.isWildcardSignOutTag(accountTag) else { return }
        let delivered = await center.deliveredNotifications()
        guard !Task.isCancelled else { return }
        let ids = Self.deliveredIdentifiersMatching(accountTag: accountTag, in: delivered)
        guard !ids.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    /// Selects delivered notification identifiers whose `userInfo[CountdownNotifications.accountTagKey]`
    /// equals `accountTag`, leaving non-countdown rows and other accounts' rows untouched.
    static func deliveredIdentifiersMatching(accountTag: String, in delivered: [UNNotification]) -> [String] {
        guard !accountTag.isEmpty, !CountdownAccountEffectsStore.isWildcardSignOutTag(accountTag) else { return [] }
        return delivered.compactMap { notification in
            let tag = notification.request.content.userInfo[CountdownNotifications.accountTagKey] as? String
            guard tag == accountTag else { return nil }
            return notification.request.identifier
        }
    }

    /// Builds a Time Sensitive countdown reminder request matching `CountdownReminders.request`,
    /// scoped by account tag via `CountdownEffects.reminderID(accountTag:key:)` and carrying
    /// `plain.cd.redacted`.
    public static func makeRequest(_ payload: CountdownReminderPayload) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = payload.title
        content.subtitle = payload.subtitle
        content.body = payload.body
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        content.categoryIdentifier = payload.isMine
            ? CountdownNotifications.senderReminderCategory
            : CountdownNotifications.reminderCategory
        if let thread = payload.thread {
            content.threadIdentifier = thread
        }
        content.userInfo = [
            NotificationChoices.conversationKey: payload.conversationID,
            CountdownNotifications.keyKey: payload.key,
            CountdownNotifications.senderKey: payload.senderAccountID,
            CountdownNotifications.seqKey: NSNumber(value: payload.seq),
            CountdownNotifications.endKey: NSNumber(value: payload.endServerMs),
            Self.redactedKey: NSNumber(value: payload.redacted),
        ]
        let identifier = payload.accountTag.isEmpty
            ? payload.id
            : CountdownEffects.reminderID(accountTag: payload.accountTag, key: payload.key)
        let seconds = max(1.0, payload.intervalSeconds)
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)
        return UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
    }

    private func currentWallMs() -> UInt64 {
        if let clock { return clock.wallNowMs() }
        return UInt64(max(0, (Date().timeIntervalSince1970 * 1_000.0).rounded()))
    }

    private static func isRedacted(userInfo: [AnyHashable: Any], body: String) -> Bool {
        if let flag = userInfo[redactedKey] as? Bool { return flag }
        if let number = userInfo[redactedKey] as? NSNumber { return number.boolValue }
        return body == CountdownWords.countdown || body.hasSuffix(": " + CountdownWords.countdown)
    }
}
#endif
