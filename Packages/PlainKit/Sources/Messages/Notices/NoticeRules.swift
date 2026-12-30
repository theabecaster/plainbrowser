import BrowserCore
import Foundation

public enum NoticeRules {
    // MARK: The toast

    /// The kind of change a toast tells. A hold, a report's outcome and anything this build does
    /// not understand never get one.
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

    /// The gravest entry that deserves a toast and has not had one; the newest change first among
    /// equals.
    public static func toastCandidate(_ notices: [ModerationNotice]) -> ModerationNotice? {
        notices
            .filter { $0.current && $0.toast && !$0.seen && toastKind($0) != nil }
            .min { a, b in
                let ga = toastGravity(toastKind(a)), gb = toastGravity(toastKind(b))
                return ga != gb ? ga < gb : a.changedAt > b.changedAt
            }
    }

    /// Lower is graver.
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

    /// Counted as the server does: Unicode scalars of the cleaned text.
    public static func appealLength(_ raw: String) -> Int { appealText(raw).unicodeScalars.count }

    public enum AppealLength: Equatable, Sendable { case tooShort, fits, tooLong }

    public static func appealFit(_ raw: String) -> AppealLength {
        let (count, bytes) = cleanedMeasure(
            raw, maxScalars: FixedChoices.moderationAppealMaxCharacters + 1,
            maxBytes: FixedChoices.moderationAppealMaxBytes
        )
        if count < FixedChoices.moderationAppealMinCharacters { return .tooShort }
        if count > FixedChoices.moderationAppealMaxCharacters || bytes > FixedChoices.moderationAppealMaxBytes {
            return .tooLong
        }
        return .fits
    }

    /// Characters left, below zero when over, or nil while the counter should not show. Counting
    /// stops `moderationAppealCounterOverLimit` past the limit, so a huge paste is never cleaned
    /// whole on every keystroke.
    public static func appealCounter(_ raw: String) -> Int? {
        let cap = FixedChoices.moderationAppealMaxCharacters + FixedChoices.moderationAppealCounterOverLimit
        let count = cleanedMeasure(raw, maxScalars: cap).scalars
        guard count >= FixedChoices.moderationAppealCounterFrom else { return nil }
        return FixedChoices.moderationAppealMaxCharacters - count
    }

    private static let whitespace = CharacterSet.whitespacesAndNewlines

    /// `appealText(raw)`'s scalar and UTF-8 byte counts, stopping once `maxScalars` or `maxBytes`
    /// is passed, without building the string.
    private static func cleanedMeasure(_ raw: String, maxScalars: Int, maxBytes: Int? = nil) -> (scalars: Int, bytes: Int) {
        var scalars = 0
        var bytes = 0
        var pendingScalars = 0
        var pendingBytes = 0
        var started = false
        for scalar in raw.unicodeScalars {
            let cleaned: Unicode.Scalar
            let isSpace: Bool
            if scalar == " " || scalar == "\n" || scalar == "\r" || scalar == "\t"
                || scalar == "\u{2028}" || scalar == "\u{2029}" || scalar == "\u{85}" {
                cleaned = " "
                isSpace = true
            } else {
                switch scalar.properties.generalCategory {
                case .control, .format: continue
                default: break
                }
                if scalar.properties.isBidiControl { continue }
                cleaned = scalar
                // All ASCII whitespace/controls were handled or dropped above.
                isSpace = cleaned.value >= 0x80 && whitespace.contains(cleaned)
            }
            if isSpace {
                if started {
                    pendingScalars += 1
                    pendingBytes += cleaned.utf8.count
                }
            } else {
                started = true
                scalars += pendingScalars + 1
                bytes += pendingBytes + cleaned.utf8.count
                pendingScalars = 0
                pendingBytes = 0
                if scalars >= maxScalars || (maxBytes.map { bytes > $0 } ?? false) {
                    return (min(scalars, maxScalars), bytes)
                }
            }
        }
        return (scalars, bytes)
    }

    /// Whether an appeal answer's appeal state agrees with its decision's state. Anything else
    /// (including unknown values) is refused before the draft is spent.
    public static func appealAnswerIsConsistent(_ notice: ModerationNotice) -> Bool {
        guard let appeal = notice.appeal else { return false }
        switch (appeal.state, notice.state) {
        case (.waiting, .active), (.upheld, .active), (.reversed, .reversed), (.withdrawn, .closed):
            return true
        default:
            return false
        }
    }

    // MARK: What an entry offers

    /// Where an entry stands for its one action.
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
        case .closed:
            if let appeal = notice.appeal, appeal.state == .upheld { return .answered(appeal) }
            return .support
        case .unknown: return .support
        case .active:
            // The target changed before the server made a new decision: never a restriction, never
            // an appeal.
            guard notice.current else { return .support }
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

    /// Whether a ban entry shows what the ban stops.
    public static func showsBanStopsLine(_ notice: ModerationNotice) -> Bool {
        notice.isUnderstood && notice.kind == .ban && notice.state == .active && notice.current
    }

    /// Whether a reversed entry shows its present-tense line: only while the reversal is still its
    /// target's current decision.
    public static func showsReversalLine(_ notice: ModerationNotice) -> Bool {
        guard notice.current, case .reversed(let restored) = standing(notice) else { return false }
        return restored
    }

    /// Whether an entry shows its rule line: for a current active decision, and for a closed one
    /// that was appealed and answered.
    public static func showsRuleLine(_ notice: ModerationNotice) -> Bool {
        guard notice.isUnderstood, notice.kind != .report, notice.rule != nil else { return false }
        if notice.state == .active { return notice.current }
        if notice.state == .closed, case .answered = standing(notice) { return true }
        return false
    }

    /// Whether an entry shows "You deleted this comment.": for any closed comment decision.
    public static func showsDeletedLine(_ notice: ModerationNotice) -> Bool {
        notice.isUnderstood && notice.state == .closed && notice.kind == .comment
    }
}
