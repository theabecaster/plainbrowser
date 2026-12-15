import Foundation
import Messages

/// Every word Notices show (docs/ui-reference.md, "Notices"): the fewest that say it, in Plain's
/// voice. Spanish comes later through the string catalog.
nonisolated enum NoticeWording {
    static var title: String { String(localized: "Notices") }

    // MARK: An entry

    static func entryTitle(_ notice: ModerationNotice) -> String {
        guard notice.isUnderstood else { return String(localized: "Notice") }
        if notice.state == .reversed { return String(localized: "Decision Reversed") }
        switch notice.kind {
        case .ban: return String(localized: "Account Closed")
        case .report: return String(localized: "Report Reviewed")
        case .comment: return notice.phase == .hidden ? String(localized: "Comment Hidden") : String(localized: "Comment Removed")
        case .unknown: return String(localized: "Notice")
        }
    }

    /// The day an entry is dated by: the change for a reversal, the decision otherwise.
    static func day(of notice: ModerationNotice) -> Date {
        notice.state == .reversed ? notice.changedAt : notice.at
    }

    static func date(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            return date.formatted(.dateTime.month(.abbreviated).day())
        }
        return date.formatted(.dateTime.month(.abbreviated).day().year())
    }

    static func rule(_ number: Int?) -> String? { number.flatMap(MessagesRule.title) }
    static var rules: String { String(localized: "Rules") }

    /// Who decided (design §4). The automatic hold says reports led to it: three people or more.
    static func decided(_ notice: ModerationNotice) -> String? {
        guard notice.isUnderstood, notice.state == .active, notice.current else { return nil }
        switch (notice.kind, notice.phase) {
        case (.comment, .hidden?):
            return notice.auto ? String(localized: "Hidden after reports. A person will decide.") : String(localized: "A person at Plain will decide.")
        case (.comment, .removed?), (.ban, _):
            return String(localized: "A person at Plain decided this.")
        default:
            return nil
        }
    }

    static var banStops: String { String(localized: "You can't use Messages or post comments. Your comments are hidden.") }

    /// A ban's rule and where it was broken, in plain words: "Harassment in messages you sent".
    /// The list's rule line and the banned Passport's reason say the same thing (lead's design
    /// note: a line of its own, "For messages you sent.", did not say what it was about).
    static func banRule(_ rule: String, basis: ModerationNotice.Basis?) -> String {
        switch basis {
        case .comments?: String(localized: "\(rule) in comments you posted")
        case .messages?: String(localized: "\(rule) in messages you sent")
        case .account?: String(localized: "\(rule) on this account")
        default: rule
        }
    }

    /// The banned Passport's reason line: the rule by its name and where it was broken, as one
    /// sentence; "breaking Plain's rules" when the rule's name is not known.
    static func banReason(rule: String?, basis: ModerationNotice.Basis?) -> String {
        let named = banRule(rule ?? String(localized: "breaking Plain's rules"), basis: basis)
        return String(localized: "Reason: \(named).")
    }

    static func appealBy(_ date: Date) -> String { String(localized: "Appeal by \(Self.date(date))") }
    static func appealSent(_ date: Date) -> String { String(localized: "Appeal sent \(Self.date(date))") }
    static var kept: String { String(localized: "Plain kept its decision.") }

    /// The answer's fixed line beyond "kept" (design §5).
    static func answer(_ answer: ModerationNotice.Appeal.Answer?) -> String? {
        switch answer {
        case .rule?: String(localized: "This broke the rule named above.")
        case .context?: String(localized: "Plain looked at the comments around it.")
        default: nil
        }
    }

    static var commentBack: String { String(localized: "Your comment is back.") }
    static var accountOpen: String { String(localized: "Your account is open again.") }
    static var deletedByYou: String { String(localized: "You deleted this comment.") }

    static func outcome(_ outcome: ModerationNotice.Outcome?) -> String? {
        switch outcome {
        case .acted?: String(localized: "Plain acted on it.")
        case .noAction?: String(localized: "No rule was broken.")
        default: nil
        }
    }

    /// "Questions: plainbrowser.com/support", the build's own web host.
    static func support(_ url: URL) -> String {
        let place = (url.host() ?? "plainbrowser.com") + url.path()
        return String(localized: "Questions: \(place)")
    }

    // MARK: The appeal

    static var appeal: String { String(localized: "Appeal") }
    static var cancel: String { String(localized: "Cancel") }
    static var askForReview: String { String(localized: "Think it's a mistake? Ask for a Review") }
    static var field: String { String(localized: "What did Plain get wrong?") }
    static var send: String { String(localized: "Send Appeal") }
    static var sending: String { String(localized: "Sending") }
    static var couldNotSend: String { String(localized: "Couldn't send. Try again.") }
    static var offline: String { String(localized: "You're offline.") }

    /// The rate limit, with the time it lifts: today's time alone, a later day with its date.
    static func limited(until: Date, now: Date = Date()) -> String {
        let time = until.formatted(.dateTime.hour().minute())
        if Calendar.current.isDate(until, inSameDayAs: now) { return String(localized: "You can appeal again at \(time).") }
        return String(localized: "You can appeal again \(date(until, now: now)), \(time).")
    }

    static func counter(_ left: Int) -> String {
        left >= 0 ? String(localized: "\(left) characters left") : String(localized: "\(-left) characters over")
    }

    // MARK: The screen

    static var couldNotLoad: String { String(localized: "Couldn't load.") }
    static var tryAgain: String { String(localized: "Try Again") }

    // MARK: The toast

    static func toast(_ kind: NoticeRules.ToastKind, host: String?) -> String {
        switch kind {
        case .closed: return String(localized: "Plain closed your account")
        case .reopened: return String(localized: "Your account is open again")
        case .answered: return String(localized: "Plain answered your appeal")
        case .reversed: return String(localized: "Plain reversed its decision on your comment")
        case .removed:
            if let host { return String(localized: "Plain removed your comment on \(host)") }
            return String(localized: "Plain removed your comment")
        case .restored:
            if let host { return String(localized: "Plain restored your comment on \(host)") }
            return String(localized: "Plain restored your comment")
        }
    }

    static var show: String { String(localized: "Show") }
}
