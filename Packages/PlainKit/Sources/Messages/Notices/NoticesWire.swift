import Foundation
import BrowserCore

/// The JSON of docs/messages-api.md §12b, as sent. Every enumerated value arrives as a string and
/// becomes `.unknown` when this build does not know it; unknown members are ignored (§3).
enum NoticesWire {
    struct Notice: Codable, Sendable {
        var id: String
        var rev: Int
        var kind: String
        var phase: String?
        var rule: Int?
        var auto: Bool
        var basis: String?
        var at: Double
        var changed_at: Double
        var host: String?
        var text: String?
        var state: String
        var restored: Bool?
        var current: Bool
        var outcome: String?
        var appeal: Appeal?
        var can_appeal: Bool
        var appeal_until: Double?
        // Always sent (api §12b), as are `auto` and `changed_at` above: an answer without one is
        // not used (reviews 110-3, 116-2, 118-3; no default invents an attribution or a date), so
        // a missing `claimed` never lets a second phone show the toast, a missing `seen` make a
        // row drawable, nor a missing `can_appeal` close the field for good.
        var seen: Bool
        var toast: Bool
        var claimed: Bool

        private enum CodingKeys: String, CodingKey {
            case id, rev, kind, phase, rule, auto, basis, at, changed_at, host, text, state,
                 restored, current, outcome, appeal, can_appeal, appeal_until, seen, toast, claimed
        }

        init(
            id: String, rev: Int, kind: String, phase: String?, rule: Int?, auto: Bool, basis: String?,
            at: Double, changed_at: Double, host: String?, text: String?, state: String, restored: Bool?,
            current: Bool, outcome: String?, appeal: Appeal?, can_appeal: Bool, appeal_until: Double?,
            seen: Bool, toast: Bool, claimed: Bool
        ) {
            self.id = id
            self.rev = rev
            self.kind = kind
            self.phase = phase
            self.rule = rule
            self.auto = auto
            self.basis = basis
            self.at = at
            self.changed_at = changed_at
            self.host = host
            self.text = text
            self.state = state
            self.restored = restored
            self.current = current
            self.outcome = outcome
            self.appeal = appeal
            self.can_appeal = can_appeal
            self.appeal_until = appeal_until
            self.seen = seen
            self.toast = toast
            self.claimed = claimed
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            rev = try c.decode(Int.self, forKey: .rev)
            kind = try c.decode(String.self, forKey: .kind)
            // Every nullable member is always sent by the server (§12b; review 130-2): missing throws, null decodes as nil.
            phase = try c.decodeNil(forKey: .phase) ? nil : c.decode(String.self, forKey: .phase)
            rule = try c.decodeNil(forKey: .rule) ? nil : c.decode(Int.self, forKey: .rule)
            auto = try c.decode(Bool.self, forKey: .auto)
            basis = try c.decodeNil(forKey: .basis) ? nil : c.decode(String.self, forKey: .basis)
            at = try c.decode(Double.self, forKey: .at)
            changed_at = try c.decode(Double.self, forKey: .changed_at)
            host = try c.decodeNil(forKey: .host) ? nil : c.decode(String.self, forKey: .host)
            text = try c.decodeNil(forKey: .text) ? nil : c.decode(String.self, forKey: .text)
            state = try c.decode(String.self, forKey: .state)
            restored = try c.decodeNil(forKey: .restored) ? nil : c.decode(Bool.self, forKey: .restored)
            current = try c.decode(Bool.self, forKey: .current)
            outcome = try c.decodeNil(forKey: .outcome) ? nil : c.decode(String.self, forKey: .outcome)
            appeal = try c.decodeNil(forKey: .appeal) ? nil : c.decode(Appeal.self, forKey: .appeal)
            can_appeal = try c.decode(Bool.self, forKey: .can_appeal)
            appeal_until = try c.decodeNil(forKey: .appeal_until) ? nil : c.decode(Double.self, forKey: .appeal_until)
            seen = try c.decode(Bool.self, forKey: .seen)
            toast = try c.decode(Bool.self, forKey: .toast)
            claimed = try c.decode(Bool.self, forKey: .claimed)
        }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id)
            try c.encode(rev, forKey: .rev)
            try c.encode(kind, forKey: .kind)
            try c.encode(phase, forKey: .phase)
            try c.encode(rule, forKey: .rule)
            try c.encode(auto, forKey: .auto)
            try c.encode(basis, forKey: .basis)
            try c.encode(at, forKey: .at)
            try c.encode(changed_at, forKey: .changed_at)
            try c.encode(host, forKey: .host)
            try c.encode(text, forKey: .text)
            try c.encode(state, forKey: .state)
            try c.encode(restored, forKey: .restored)
            try c.encode(current, forKey: .current)
            try c.encode(outcome, forKey: .outcome)
            try c.encode(appeal, forKey: .appeal)
            try c.encode(can_appeal, forKey: .can_appeal)
            try c.encode(appeal_until, forKey: .appeal_until)
            try c.encode(seen, forKey: .seen)
            try c.encode(toast, forKey: .toast)
            try c.encode(claimed, forKey: .claimed)
        }
    }

    struct Appeal: Codable, Sendable {
        var state: String
        var at: Double
        var answered_at: Double?
        var answer: String?
        var note: String?

        private enum CodingKeys: String, CodingKey {
            case state, at, answered_at, answer, note
        }

        init(state: String, at: Double, answered_at: Double?, answer: String?, note: String?) {
            self.state = state
            self.at = at
            self.answered_at = answered_at
            self.answer = answer
            self.note = note
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            state = try c.decode(String.self, forKey: .state)
            at = try c.decode(Double.self, forKey: .at)
            answered_at = try c.decodeNil(forKey: .answered_at) ? nil : c.decode(Double.self, forKey: .answered_at)
            answer = try c.decodeNil(forKey: .answer) ? nil : c.decode(String.self, forKey: .answer)
            note = try c.decodeNil(forKey: .note) ? nil : c.decode(String.self, forKey: .note)
        }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(state, forKey: .state)
            try c.encode(at, forKey: .at)
            try c.encode(answered_at, forKey: .answered_at)
            try c.encode(answer, forKey: .answer)
            try c.encode(note, forKey: .note)
        }
    }

    struct List: Codable, Sendable {
        var notices: [Notice]
        var unseen: Int?
        /// `null` on the last page; never left out (§12b): a page without it is not complete, it
        /// is not used.
        var next: String?

        private enum CodingKeys: String, CodingKey {
            case notices, unseen, next
        }

        init(notices: [Notice], unseen: Int?, next: String?) {
            self.notices = notices
            self.unseen = unseen
            self.next = next
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            notices = try c.decode([Notice].self, forKey: .notices)
            unseen = try c.decodeIfPresent(Int.self, forKey: .unseen)
            // Throws when the member is missing.
            next = try c.decodeNil(forKey: .next) ? nil : c.decode(String.self, forKey: .next)
        }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(notices, forKey: .notices)
            try c.encodeIfPresent(unseen, forKey: .unseen)
            try c.encode(next, forKey: .next)
        }
    }

    struct One: Codable, Sendable {
        var notice: Notice
    }

    struct Many: Codable, Sendable {
        var notices: [Notice]
    }

    /// An error body; `notice` rides on the appeal route's 409s.
    struct ErrorBody: Codable, Sendable {
        var error: String
        var notice: Notice?
        var retry_after_s: Double?
    }

    /// At most `limit` characters (Unicode scalars): longer is not the server's (review 121-1).
    static func clip(_ text: String, _ limit: Int) -> String {
        text.unicodeScalars.count <= limit ? text : String(String.UnicodeScalarView(text.unicodeScalars.prefix(limit)))
    }

    static func date(_ ms: Double) -> Date { Date(timeIntervalSince1970: ms / 1000) }
    static func ms(_ date: Date) -> Double { (date.timeIntervalSince1970 * 1000).rounded() }

    static func value(_ wire: Notice) -> ModerationNotice {
        ModerationNotice(
            id: wire.id.lowercased(), rev: wire.rev, kind: kind(wire.kind), phase: wire.phase.map(phase), rule: wire.rule,
            auto: wire.auto, basis: wire.basis.map(basis), at: date(wire.at), changedAt: date(wire.changed_at),
            host: wire.host, text: wire.text.map { clip($0, FixedChoices.noticesTextScalars) }, state: state(wire.state),
            restored: wire.restored, current: wire.current, outcome: wire.outcome.map(outcome),
            appeal: wire.appeal.map(appeal), canAppeal: wire.can_appeal, appealUntil: wire.appeal_until.map(date),
            seen: wire.seen, toast: wire.toast, claimed: wire.claimed
        )
    }

    static func wire(_ notice: ModerationNotice) -> Notice {
        Notice(
            id: notice.id, rev: notice.rev, kind: raw(notice.kind), phase: notice.phase.map(raw), rule: notice.rule,
            auto: notice.auto, basis: notice.basis.map(raw), at: ms(notice.at), changed_at: ms(notice.changedAt),
            host: notice.host, text: notice.text, state: raw(notice.state), restored: notice.restored,
            current: notice.current, outcome: notice.outcome.map(raw), appeal: notice.appeal.map(wire),
            can_appeal: notice.canAppeal, appeal_until: notice.appealUntil.map(ms), seen: notice.seen,
            toast: notice.toast, claimed: notice.claimed
        )
    }

    private static func appeal(_ wire: Appeal) -> ModerationNotice.Appeal {
        ModerationNotice.Appeal(
            state: appealState(wire.state), at: date(wire.at), answeredAt: wire.answered_at.map(date),
            answer: wire.answer.map(answer), note: wire.note.map { clip($0, FixedChoices.noticesNoteScalars) }
        )
    }

    private static func wire(_ appeal: ModerationNotice.Appeal) -> Appeal {
        Appeal(
            state: raw(appeal.state), at: ms(appeal.at), answered_at: appeal.answeredAt.map(ms), answer: appeal.answer.map(raw),
            note: appeal.note
        )
    }

    // MARK: Values

    static func kind(_ raw: String) -> ModerationNotice.Kind {
        switch raw {
        case "comment": .comment
        case "ban": .ban
        case "report": .report
        default: .unknown(raw)
        }
    }

    static func raw(_ kind: ModerationNotice.Kind) -> String {
        switch kind {
        case .comment: "comment"
        case .ban: "ban"
        case .report: "report"
        case .unknown(let raw): raw
        }
    }

    static func phase(_ raw: String) -> ModerationNotice.Phase {
        switch raw {
        case "hidden": .hidden
        case "removed": .removed
        default: .unknown(raw)
        }
    }

    static func raw(_ phase: ModerationNotice.Phase) -> String {
        switch phase {
        case .hidden: "hidden"
        case .removed: "removed"
        case .unknown(let raw): raw
        }
    }

    static func basis(_ raw: String) -> ModerationNotice.Basis {
        switch raw {
        case "comments": .comments
        case "messages": .messages
        case "account": .account
        default: .unknown(raw)
        }
    }

    static func raw(_ basis: ModerationNotice.Basis) -> String {
        switch basis {
        case .comments: "comments"
        case .messages: "messages"
        case .account: "account"
        case .unknown(let raw): raw
        }
    }

    static func state(_ raw: String) -> ModerationNotice.State {
        switch raw {
        case "active": .active
        case "reversed": .reversed
        case "closed": .closed
        default: .unknown(raw)
        }
    }

    static func raw(_ state: ModerationNotice.State) -> String {
        switch state {
        case .active: "active"
        case .reversed: "reversed"
        case .closed: "closed"
        case .unknown(let raw): raw
        }
    }

    static func outcome(_ raw: String) -> ModerationNotice.Outcome {
        switch raw {
        case "acted": .acted
        case "no_action": .noAction
        default: .unknown(raw)
        }
    }

    static func raw(_ outcome: ModerationNotice.Outcome) -> String {
        switch outcome {
        case .acted: "acted"
        case .noAction: "no_action"
        case .unknown(let raw): raw
        }
    }

    static func appealState(_ raw: String) -> ModerationNotice.Appeal.State {
        switch raw {
        case "waiting": .waiting
        case "upheld": .upheld
        case "reversed": .reversed
        case "withdrawn": .withdrawn
        default: .unknown(raw)
        }
    }

    static func raw(_ state: ModerationNotice.Appeal.State) -> String {
        switch state {
        case .waiting: "waiting"
        case .upheld: "upheld"
        case .reversed: "reversed"
        case .withdrawn: "withdrawn"
        case .unknown(let raw): raw
        }
    }

    static func answer(_ raw: String) -> ModerationNotice.Appeal.Answer {
        switch raw {
        case "kept": .kept
        case "rule": .rule
        case "context": .context
        default: .unknown(raw)
        }
    }

    static func raw(_ answer: ModerationNotice.Appeal.Answer) -> String {
        switch answer {
        case .kept: "kept"
        case .rule: "rule"
        case .context: "context"
        case .unknown(let raw): raw
        }
    }
}
