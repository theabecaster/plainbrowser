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
            .filter { $0.current && $0.toast && !$0.seen && toastKind($0) != nil }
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

    /// The counter's number (characters left, below zero when over), or nil while it should not
    /// show: only in the last stretch before the limit, stopping once past the limit plus
    /// `moderationAppealCounterOverLimit` so a huge paste is never cleaned whole on every
    /// keystroke (review 133-7).
    public static func appealCounter(_ raw: String) -> Int? {
        let cap = FixedChoices.moderationAppealMaxCharacters + FixedChoices.moderationAppealCounterOverLimit
        let count = cleanedMeasure(raw, maxScalars: cap).scalars
        guard count >= FixedChoices.moderationAppealCounterFrom else { return nil }
        return FixedChoices.moderationAppealMaxCharacters - count
    }

    private static let whitespace = CharacterSet.whitespacesAndNewlines

    /// Cleaned Unicode scalar and UTF-8 byte counts of `raw`, stopping once the trimmed count
    /// reaches `maxScalars` or exceeds `maxBytes`. Matches `appealText(raw)`'s counts up to the
    /// bound without allocating a cleaned string or scanning past it.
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

    /// Whether an appeal answer's appeal state agrees with its decision's state (review 133-3):
    /// waiting or upheld on an active decision, reversed on a reversed one, withdrawn on a closed
    /// one. Anything else (including unknown values) is refused before the draft is spent.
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
        case .closed:
            if let appeal = notice.appeal, appeal.state == .upheld { return .answered(appeal) }
            return .support
        case .unknown: return .support
        case .active:
            // A non-current active entry never stands as a restriction or offers an appeal
            // (deploy overlap: the target changed before the backfill made a new decision).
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

    /// Whether a ban entry shows what the ban stops ("You can't use Messages or post comments.
    /// Your comments are hidden."): only while the ban is active and still its target's current
    /// decision.
    public static func showsBanStopsLine(_ notice: ModerationNotice) -> Bool {
        notice.isUnderstood && notice.kind == .ban && notice.state == .active && notice.current
    }

    /// Whether a reversed entry shows its present-tense line ("Your account is open again." for a
    /// ban, "Your comment is back." for a restored comment): only while the reversal is still its
    /// target's current decision.
    public static func showsReversalLine(_ notice: ModerationNotice) -> Bool {
        guard notice.current, case .reversed(let restored) = standing(notice) else { return false }
        return restored
    }

    /// Whether an entry shows its rule line ("Spam and scams · Rules"): for a current active
    /// decision, and for a closed decision whose standing is `.answered` (so "This broke the rule
    /// named above." always has its rule above it).
    public static func showsRuleLine(_ notice: ModerationNotice) -> Bool {
        guard notice.isUnderstood, notice.kind != .report, notice.rule != nil else { return false }
        if notice.state == .active { return notice.current }
        if notice.state == .closed, case .answered = standing(notice) { return true }
        return false
    }

    /// Whether an entry shows the "You deleted this comment." line: for any closed comment
    /// decision, whatever its appeal standing.
    public static func showsDeletedLine(_ notice: ModerationNotice) -> Bool {
        notice.isUnderstood && notice.state == .closed && notice.kind == .comment
    }
}
