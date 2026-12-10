import BrowserCore
import Foundation

/// The rules the app keeps for Notices, as pure functions (tests: `NoticeRulesTests`).
public enum NoticeRules {
    // MARK: The toast

    /// The kind of change a toast tells (design §3). A hold, a report's outcome and anything this
    /// build does not understand never get one.
    public enum ToastKind: Hashable, Sendable {
        case closed, removed, restored, reversed, reopened, answered
    }

    /// What a toast for this entry would say, or nil when it gets none.
    public static func toastKind(_ notice: ModerationNotice) -> ToastKind? {
        guard notice.isUnderstood else { return nil }
        switch (notice.kind, notice.state) {
        case (.ban, .active):
            return notice.appeal?.state == .upheld ? .answered : .closed
        case (.ban, .reversed):
            return .reopened
        case (.comment, .active):
            guard notice.phase == .removed else { return nil }
            return notice.appeal?.state == .upheld ? .answered : .removed
        case (.comment, .reversed):
            return notice.restored == true ? .restored : .reversed
        default:
            return nil
        }
    }

    /// The gravest entry that deserves a toast and has not had one: a closed account, then a
    /// removal, then answers and reversals; the newest change first among equals. Nil when none.
    public static func toastCandidate(_ notices: [ModerationNotice]) -> ModerationNotice? {
        notices
            .filter { $0.toast && !$0.seen && toastKind($0) != nil }
            .min { a, b in
                let ga = toastGravity(toastKind(a)), gb = toastGravity(toastKind(b))
                return ga != gb ? ga < gb : a.changedAt > b.changedAt
            }
    }

    /// How grave a toast's change is: lower first (a closed account, a removal, the rest).
    public static func toastGravity(_ kind: ToastKind?) -> Int {
        switch kind {
        case .closed?: 0
        case .removed?: 1
        default: 2
        }
    }

    // MARK: The appeal's text

    /// The text as the server will keep it (api §12b): line breaks become spaces; control, format
    /// and bidi characters are dropped; the ends are trimmed.
    public static func appealText(_ raw: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            if scalar == "\n" || scalar == "\r" || scalar == "\t" || scalar == "\u{2028}" || scalar == "\u{2029}" || scalar == "\u{85}" {
                scalars.append(" ")
                continue
            }
            switch scalar.properties.generalCategory {
            case .control, .format: continue
            default: break
            }
            if scalar.properties.isBidiControl { continue }
            scalars.append(scalar)
        }
        return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Characters as the server counts them: Unicode scalars of the cleaned text.
    public static func appealLength(_ raw: String) -> Int { appealText(raw).unicodeScalars.count }

    public enum AppealLength: Equatable, Sendable { case tooShort, fits, tooLong }

    public static func appealFit(_ raw: String) -> AppealLength {
        let text = appealText(raw)
        let count = text.unicodeScalars.count
        if count < FixedChoices.moderationAppealMinCharacters { return .tooShort }
        if count > FixedChoices.moderationAppealMaxCharacters || text.utf8.count > FixedChoices.moderationAppealMaxBytes {
            return .tooLong
        }
        return .fits
    }

    /// The counter's number (characters left, below zero when over), or nil while it should not
    /// show: only in the last stretch before the limit.
    public static func appealCounter(_ raw: String) -> Int? {
        let count = appealLength(raw)
        guard count >= FixedChoices.moderationAppealCounterFrom else { return nil }
        return FixedChoices.moderationAppealMaxCharacters - count
    }

    // MARK: What an entry offers

    /// Where an entry stands for its one action (design §8: "nobody can be stranded").
    public enum Standing: Equatable, Sendable {
        /// Appeal, with its last day when known.
        case canAppeal(until: Date?)
        /// An appeal waits for its answer.
        case waiting(since: Date)
        /// The decision stands after an appeal: the answer, and the support line.
        case answered(ModerationNotice.Appeal)
        /// Reversed: nothing to do.
        case reversed(restored: Bool)
        /// Nothing more in the app: the support line (window closed, closed, unknown values).
        case support
        /// A report entry: no action, only its outcome and the support line.
        case reviewed
    }

    public static func standing(_ notice: ModerationNotice) -> Standing {
        guard notice.isUnderstood else { return .support }
        if notice.kind == .report { return .reviewed }
        switch notice.state {
        case .reversed: return .reversed(restored: notice.kind == .ban || notice.restored == true)
        case .closed, .unknown: return .support
        case .active: break
        }
        if let appeal = notice.appeal {
            switch appeal.state {
            case .waiting: return .waiting(since: appeal.at)
            case .upheld: return .answered(appeal)
            case .reversed, .withdrawn, .unknown: return .support
            }
        }
        return notice.canAppeal ? .canAppeal(until: notice.appealUntil) : .support
    }
}
