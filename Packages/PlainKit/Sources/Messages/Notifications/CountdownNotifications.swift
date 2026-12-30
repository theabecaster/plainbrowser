import Foundation
import MessagesCore
import UserNotifications

/// Countdowns in notifications: the answer buttons on a countdown's row, the reminder at zero, and
/// the extension's row decoration.
public enum CountdownNotifications {
    /// A countdown message's row: In, Late, Can't, which answer without opening Plain, on a locked
    /// phone too.
    public static let category = "countdown"
    public static let answerIn = "countdown.in"
    public static let answerLate = "countdown.late"
    public static let answerOut = "countdown.out"
    /// The reminder at zero: a recipient's has no buttons; the sender's has Nudge, which opens the
    /// chat.
    public static let reminderCategory = "countdown.reminder"
    public static let senderReminderCategory = "countdown.reminder.mine"
    public static let nudgeAction = "countdown.nudge"
    /// One reminder identifier per countdown, so scheduling twice replaces it.
    public static let reminderPrefix = "countdown."
    /// `userInfo` key: the message's client id.
    public static let messageKey = "plain.m"
    public static let keyKey = "plain.k"
    public static let senderKey = "plain.s"
    public static let seqKey = "plain.q"
    public static let endKey = "plain.e"
    /// `userInfo` flag marking a redacted reminder request or delivered row.
    public static let redactedKey = "plain.cd.redacted"
    /// `userInfo` key: the opaque per-install tag of the account that decrypted the push, so a tap
    /// after an account switch is ignored before touching the journal.
    public static let accountTagKey = "plain.cd.a"

    /// `"countdown.<accountTag>.<key>"`.
    public static func reminderID(accountTag: String, key: String) -> String {
        CountdownEffects.reminderID(accountTag: accountTag, key: key)
    }

    /// Also parses the legacy form without an account tag, `"countdown.<key>"`.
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

    public static func answer(forAction action: String) -> CountdownAnswer? {
        switch action {
        case answerIn: .going
        case answerLate: .late
        case answerOut: .out
        default: nil
        }
    }

    // MARK: The extension

    /// The row's category, metadata and subtitle for a countdown that still runs by the sender's
    /// clock (the extension has no server time; the app decides for real when a button is pressed).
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
        // Buttons only with an account tag: an untagged row could act under a different account.
        if validTag != nil {
            c.categoryIdentifier = category
        } else if c.categoryIdentifier == category {
            c.categoryIdentifier = ""
        }
    }
}

public enum CountdownWords {
    public static let countdown = String(localized: "Countdown")
    public static let answerIn = String(localized: "I'm in")
    public static let answerLate = String(localized: "Late")
    public static let answerOut = String(localized: "Can't")
    public static let nudge = String(localized: "Nudge")
    public static let now = String(localized: "Now")
    /// Prefix on the sender's own reminder, so it never reads as a message from themselves.
    public static let you = String(localized: "You")

    /// "10 min", "1 hr 5 min", "less than a minute".
    public static func left(ms: UInt64) -> String {
        let minutes = Int((ms + 59_999) / 60_000)
        if ms < 60_000 { return String(localized: "Less than a minute") }
        if minutes < 60 { return String(localized: "\(minutes) min") }
        let h = minutes / 60, m = minutes % 60
        return m == 0 ? String(localized: "\(h) hr") : String(localized: "\(h) hr \(m) min")
    }

    /// The sender's reminder: "Now · Ana, Leo in"; nobody: "Now".
    public static func senderNow(names: [String]) -> String {
        names.isEmpty ? now : String(localized: "Now · \(names.joined(separator: ", ")) in", comment: "The names of the people coming, after the countdown reached zero")
    }
}
