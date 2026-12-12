import Foundation

/// One entry of the account's Notices (docs/messages-api.md §12b, design
/// docs/research/mod-notices-design.md §4): what Plain did to the person's own comment or
/// account, or, for a person who reported, whether Plain acted. Built from the server's `Notice`;
/// a value this build does not know is kept as `.unknown`, so the entry still shows its date and
/// the support line (§12b: "A value the app does not know … shows the entry's date and
/// 'Questions: plainbrowser.com/support'").
///
/// No member carries a reporter, a report's words or a count of reports: the server sends none.
public struct ModerationNotice: Identifiable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable { case comment, ban, report, unknown(String) }
    public enum Phase: Hashable, Sendable { case hidden, removed, unknown(String) }
    public enum Basis: Hashable, Sendable { case comments, messages, account, unknown(String) }
    public enum State: Hashable, Sendable { case active, reversed, closed, unknown(String) }
    public enum Outcome: Hashable, Sendable { case acted, noAction, unknown(String) }

    /// The appeal of the current decision, as the server tells it.
    public struct Appeal: Hashable, Sendable {
        public enum State: Hashable, Sendable { case waiting, upheld, reversed, withdrawn, unknown(String) }
        public enum Answer: Hashable, Sendable { case kept, rule, context, unknown(String) }
        public var state: State
        public var at: Date
        public var answeredAt: Date?
        public var answer: Answer?
        /// The operator's own words (at most 280 characters, no links, no other handles).
        public var note: String?

        public init(state: State, at: Date, answeredAt: Date? = nil, answer: Answer? = nil, note: String? = nil) {
            self.state = state
            self.at = at
            self.answeredAt = answeredAt
            self.answer = answer
            self.note = note
        }
    }

    public var id: String
    /// Rises at each change the person should hear of. The acknowledgment names it.
    public var rev: Int
    public var kind: Kind
    public var phase: Phase?
    /// The rule by number (1 to 11); nil for a hidden comment and a report entry.
    public var rule: Int?
    /// True only while a comment is hidden by the automatic hold (reports by 3 or more people).
    public var auto: Bool
    public var basis: Basis?
    /// When the restriction began (a report entry: when the report was sent).
    public var at: Date
    public var changedAt: Date
    public var host: String?
    /// The person's own comment as they wrote it; nil for a ban and a report entry.
    public var text: String?
    public var state: State
    /// A reversed comment: readable again now or not.
    public var restored: Bool?
    /// Whether this decision is still its target's current one; false once a newer decision has
    /// acted on the same comment or account.
    public var current: Bool
    public var outcome: Outcome?
    public var appeal: Appeal?
    /// The server allows an appeal now: active, not appealed yet, shown, window open.
    public var canAppeal: Bool
    /// The last day to appeal; nil until the decision has been shown.
    public var appealUntil: Date?
    /// An app acknowledged showing this revision.
    public var seen: Bool
    /// This revision deserves a toast and no app has acknowledged it.
    public var toast: Bool
    /// Seen, and this phone's acknowledgment is the one that counted it: of two phones that
    /// acknowledge at once, only this one shows the toast. True from a server that does not say.
    public var claimed: Bool

    public init(
        id: String, rev: Int, kind: Kind, phase: Phase? = nil, rule: Int? = nil, auto: Bool = false, basis: Basis? = nil,
        at: Date, changedAt: Date? = nil, host: String? = nil, text: String? = nil, state: State = .active,
        restored: Bool? = nil, current: Bool = true, outcome: Outcome? = nil, appeal: Appeal? = nil,
        canAppeal: Bool = false, appealUntil: Date? = nil, seen: Bool = false, toast: Bool = false, claimed: Bool = true
    ) {
        self.id = id
        self.rev = rev
        self.kind = kind
        self.phase = phase
        self.rule = rule
        self.auto = auto
        self.basis = basis
        self.at = at
        self.changedAt = changedAt ?? at
        self.host = host
        self.text = text
        self.state = state
        self.restored = restored
        self.current = current
        self.outcome = outcome
        self.appeal = appeal
        self.canAppeal = canAppeal
        self.appealUntil = appealUntil
        self.seen = seen
        self.toast = toast
        self.claimed = claimed
    }

    /// Every value is one this build knows how to say. Otherwise the entry shows only its date
    /// and the support line.
    public var isUnderstood: Bool {
        switch kind {
        case .unknown: return false
        case .comment:
            switch phase {
            case .hidden?, .removed?: break
            default: return false
            }
        case .ban, .report: break
        }
        if case .unknown = state { return false }
        if case .unknown? = basis { return false }
        if case .unknown? = outcome { return false }
        if case .unknown? = appeal?.state { return false }
        if case .unknown? = appeal?.answer { return false }
        if kind == .report, outcome == nil { return false }
        if let rule, !Self.knownRules.contains(rule) { return false }
        return true
    }

    /// The rules this build can name: Messages' nine and Site Comments' two (FeatureUI's
    /// `MessagesRule`; a test keeps the two in step). A newer rule shows as a newer value does.
    public static let knownRules = 1...11

    /// What the appeal route names as this decision's phase: the comment's phase, or "ban".
    public var appealPhase: String? {
        switch (kind, phase) {
        case (.ban, _): "ban"
        case (.comment, .hidden?): "hidden"
        case (.comment, .removed?): "removed"
        default: nil
        }
    }

    /// The pair the acknowledgment names.
    public var key: Key { Key(id: id, rev: rev) }

    public struct Key: Hashable, Sendable {
        public var id: String
        public var rev: Int
        public init(id: String, rev: Int) {
            self.id = id
            self.rev = rev
        }
    }
}
