import Foundation
import MessagesCore
import UserNotifications

/// Countdowns in notifications (docs/research/chat-timer-plan.md §5.2, §13.3, §14.8): the answer
/// buttons on a countdown's row, the reminder at zero, and the extension's remove-only rule.
public enum CountdownNotifications {
    /// A countdown message's row: In, Late, Can't, which answer without opening Plain (`options: []`,
    /// as Reply: usable on a locked phone, D7).
    public static let category = "countdown"
    public static let answerIn = "countdown.in"
    public static let answerLate = "countdown.late"
    public static let answerOut = "countdown.out"
    /// The reminder at zero: a recipient's (no buttons), the sender's (Nudge, which opens the chat).
    public static let reminderCategory = "countdown.reminder"
    public static let senderReminderCategory = "countdown.reminder.mine"
    public static let nudgeAction = "countdown.nudge"
    /// The reminder's identifier: one per countdown, so scheduling twice replaces it.
    public static let reminderPrefix = "countdown."
    /// `userInfo` keys: the message's client id on a countdown's row; on a reminder, what the
    /// extension checks before it removes one (§14.8 R1).
    public static let messageKey = "plain.m"
    public static let keyKey = "plain.k"
    public static let senderKey = "plain.s"
    public static let seqKey = "plain.q"
    public static let endKey = "plain.e"
    /// `userInfo` boolean flag marking a redacted reminder request or delivered row (§13.3, R17).
    public static let redactedKey = "plain.cd.redacted"
    /// `userInfo` opaque per-install account tag of the account that decrypted a countdown push
    /// (§5.1, §13.3), so a tap after an account switch is ignored before touching the journal.
    public static let accountTagKey = "plain.cd.a"

    /// Account-scoped reminder identifier: `"countdown.<accountTag>.<key>"` (§13.3).
    public static func reminderID(accountTag: String, key: String) -> String {
        CountdownEffects.reminderID(accountTag: accountTag, key: key)
    }

    /// Parses either an account-scoped `"countdown.<accountTag>.<key>"` or a legacy 2-part
    /// `"countdown.<key>"` reminder identifier.
    public static func parseReminderID(_ id: String) -> ParsedCountdownReminderID? {
        CountdownEffects.parseReminderID(id)
    }

    static var categories: [UNNotificationCategory] {
        let answers = [
            UNNotificationAction(identifier: answerIn, title: CountdownWords.answerIn, options: []),
            UNNotificationAction(identifier: answerLate, title: CountdownWords.answerLate, options: []),
            UNNotificationAction(identifier: answerOut, title: CountdownWords.answerOut, options: []),
        ]
        return [
            UNNotificationCategory(
                identifier: category, actions: answers, intentIdentifiers: ["INSendMessageIntent"],
                hiddenPreviewsBodyPlaceholder: NotificationChoices.genericBody, options: []
            ),
            UNNotificationCategory(
                identifier: reminderCategory, actions: [], intentIdentifiers: [], hiddenPreviewsBodyPlaceholder: CountdownWords.countdown, options: []
            ),
            UNNotificationCategory(
                identifier: senderReminderCategory,
                actions: [UNNotificationAction(identifier: nudgeAction, title: CountdownWords.nudge, options: [.foreground])],
                intentIdentifiers: [], hiddenPreviewsBodyPlaceholder: CountdownWords.countdown, options: []
            ),
        ]
    }

    /// The answer an action stands for.
    public static func answer(forAction action: String) -> CountdownAnswer? {
        switch action {
        case answerIn: .going
        case answerLate: .late
        case answerOut: .out
        default: nil
        }
    }

    // MARK: The extension

    /// The row's category, metadata (`keyKey`, `senderKey`, `messageKey`, `accountTagKey`), and
    /// subtitle for a countdown that still runs by the sender's clock (the extension has no server
    /// time; the app decides for real when a button is pressed).
    static func decorate(
        _ c: UNMutableNotificationContent,
        plan: NotificationPlan,
        nowMs: UInt64,
        accountTag: String? = nil
    ) {
        guard case .countdown(let key, let duration, let senderTs, let sender, _) = plan.countdown else { return }
        let end = senderTs + duration * 1000
        c.userInfo[keyKey] = key
        c.userInfo[senderKey] = sender.uuidString
        if let message = plan.messageID { c.userInfo[messageKey] = message.uuidString }
        let validTag: String? = if let accountTag,
            !accountTag.isEmpty,
            !CountdownAccountEffectsStore.isWildcardSignOutTag(accountTag)
        {
            accountTag
        } else {
            nil
        }
        if let validTag { c.userInfo[accountTagKey] = validTag }
        // A hidden message, or a link under a chat's hidden media, says nothing of its countdown.
        guard end > nowMs, !plan.madeHidden, !(plan.carriesMedia && plan.madeHidingMedia) else { return }
        c.subtitle = CountdownWords.left(ms: end - nowMs)
        // Install the actionable countdown category only when an account tag was computed so an
        // untagged row never exposes buttons that could act under a different account (F5).
        if validTag != nil {
            c.categoryIdentifier = category
        } else if c.categoryIdentifier == category {
            c.categoryIdentifier = ""
        }
    }

    /// Pending reminders the extension may remove for this push (§14.8 R1): a valid cancel of the
    /// reminder's own countdown, or a newer countdown of the same sender in the same chat, each
    /// only when the reminder's stored sender, chat, `seq` and end agree. Never adds or moves one.
    static func removals(for plan: NotificationPlan, pending: [UNNotificationRequest], nowMs: UInt64) -> [String] {
        guard let countdown = plan.countdown, let conversation = plan.conversation?.uuidString else { return [] }
        var out = [String]()
        for request in pending where request.identifier.hasPrefix(reminderPrefix) {
            let info = request.content.userInfo
            guard info[NotificationChoices.conversationKey] as? String == conversation, let sender = info[senderKey] as? String,
                  let storedSeq = (info[seqKey] as? NSNumber)?.uint64Value, info[endKey] is NSNumber,
                  let key = info[keyKey] as? String,
                  // The extension has no server time. The reminder's own fire date is the end the
                  // app set from server time on this phone's clock: a change that lands before it
                  // was accepted (`at` ≤ its arrival) before the end, within the app's clock sample.
                  let fires = (request.trigger as? UNTimeIntervalNotificationTrigger)?.nextTriggerDate(),
                  Double(nowMs) / 1000 < fires.timeIntervalSince1970
            else { continue }
            switch countdown {
            case .change(let target, let by, let seq, let isCancel):
                if isCancel, key == target, by.uuidString == sender, seq > storedSeq { out.append(request.identifier) }
            case .countdown(let newKey, _, _, let by, let seq):
                if newKey != key, by.uuidString == sender, seq > storedSeq { out.append(request.identifier) }
            }
        }
        return out
    }
}

/// The words of countdowns in notifications. Plain's wording style: short, no emoji of Plain's.
public enum CountdownWords {
    public static let countdown = "Countdown"
    public static let answerIn = "I'm In"
    public static let answerLate = "Late"
    public static let answerOut = "Can't"
    public static let nudge = "Nudge"
    public static let now = "Now"
    /// Prefix on the sender's own reminder body so it never reads as a message from themselves.
    public static let you = "You"

    /// "10 min", "1 hr 5 min", "less than a minute".
    public static func left(ms: UInt64) -> String {
        let minutes = Int((ms + 59_999) / 60_000)
        if ms < 60_000 { return "Less than a minute" }
        if minutes < 60 { return "\(minutes) min" }
        let h = minutes / 60, m = minutes % 60
        return m == 0 ? "\(h) hr" : "\(h) hr \(m) min"
    }

    /// The sender's reminder: "Now · Ana, Leo in"; nobody: "Now".
    public static func senderNow(names: [String]) -> String {
        names.isEmpty ? now : now + " · " + names.joined(separator: ", ") + " in"
    }
}
