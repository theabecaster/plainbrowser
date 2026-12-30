import Foundation

// Countdowns on messages: the body members, the countdown's key, the compatibility line, and
// `CountdownTimeline`, the one fold every phone runs over the encrypted events. Nothing here
// touches the store, the clock or the system.

extension MessagesRules {
    /// A countdown's length in seconds: at most 4 hours, so 3 extensions and the 15-minute settle
    /// still end inside a Live Activity's 8 hours.
    public static let countdownMinSeconds: UInt64 = 60
    public static let countdownMaxSeconds: UInt64 = 14_400
    /// "+5 Min": exactly 300 s, at most 3 times (§4.5).
    public static let countdownExtendSeconds: UInt64 = 300
    public static let countdownMaxExtensions = 3
    // No hourly cap per chat; a few old builds still void a sender's fifth start in an hour.
}

/// An answer to a countdown (§13.2): a reaction with a fixed emoji and `answer`.
public enum CountdownAnswer: String, CaseIterable, Sendable {
    case going = "in"
    case late
    case out

    /// The emoji an answer travels with; an old build shows it as a reaction.
    public var emoji: String {
        switch self {
        case .going: "👍"
        case .late: "⏳"
        case .out: "👎"
        }
    }

    /// In and Late ask for the reminder at zero.
    public var asksForReminder: Bool { self != .out }
}

/// What a body says about countdowns, read defensively from its raw bytes: a member of the wrong
/// shape makes only the countdown void, never the message. The protocol's own JSON rules (strict
/// parsing, no fractions) already ran in `Body.parse`.
public enum CountdownBody {
    public static let member = "countdown"
    public static let changeMember = "countdown_change"
    public static let answerMember = "answer"

    /// A `countdown` member: its length and the compatibility line's UTF-16 length.
    public struct Countdown: Equatable, Sendable {
        public let durationS: UInt64
        /// The units of `text` the sender added for old builds ("\n⏱ 10 min"), or nil.
        public let line: Int?

        public init(durationS: UInt64, line: Int?) {
            self.durationS = durationS
            self.line = line
        }
    }

    /// A `countdown_change` member (§13.1).
    public enum Change: Equatable, Sendable {
        case extend(target: ID16)
        case cancel(target: ID16)

        public var target: ID16 {
            switch self {
            case .extend(let t), .cancel(let t): t
            }
        }
    }

    private static func object(_ body: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }

    /// An integer JSON number (never a bool, a fraction or a string).
    private static func integer(_ value: Any?) -> Int64? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        guard d.rounded() == d, abs(d) < 9.0e15 else { return nil }
        return n.int64Value
    }

    /// The countdown a `text` or `card` body carries, or nil (absent, or any member out of shape).
    public static func countdown(inBody body: Data) -> Countdown? {
        // A body with both a countdown and a change is neither: one message never starts one
        // countdown and moves another at the same place in the order.
        guard let o = object(body), let t = o["t"] as? String, t == "text" || t == "card", o[changeMember] == nil,
              let c = o[member] as? [String: Any], let d = integer(c["duration_s"]), d >= 0
        else { return nil }
        let duration = UInt64(d)
        guard (MessagesRules.countdownMinSeconds...MessagesRules.countdownMaxSeconds).contains(duration) else { return nil }
        var line: Int?
        if c["line"] != nil {
            guard let l = integer(c["line"]), l > 1, l <= 64 else { return nil }
            line = Int(l)
        }
        return Countdown(durationS: duration, line: line)
    }

    /// The change a `text` body carries, or nil. A change has no `mentions`, exactly one of `add_s`
    /// (300) and `cancel` (true), and a target id. The caller, which knows the envelope, checks the
    /// reply header.
    public static func change(inBody body: Data) -> Change? {
        guard let o = object(body), o["t"] as? String == "text", o["mentions"] == nil, o["mention_ranges"] == nil, o[member] == nil,
              let c = o[changeMember] as? [String: Any], let raw = c["target"] as? String, let target = ID16(uuidString: raw),
              raw == raw.lowercased()
        else { return nil }
        let add = c["add_s"]
        let cancel = c["cancel"]
        switch (add, cancel) {
        case (.some(let a), nil):
            guard let s = integer(a), UInt64(max(0, s)) == MessagesRules.countdownExtendSeconds else { return nil }
            return .extend(target: target)
        case (nil, .some(let x)):
            guard let n = x as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID(), n.boolValue else { return nil }
            return .cancel(target: target)
        default:
            return nil
        }
    }

    /// The answer a `reaction` body carries: only with its own emoji and not a removal. A reaction
    /// with no `answer` member whose emoji is an answer's (👍 In, ⏳ Late, 👎 Can't) counts as that
    /// answer too; an `answer` member that names another answer than its emoji counts as none.
    public static func answer(inBody body: Data, emoji: String, remove: Bool) -> CountdownAnswer? {
        guard !remove, let o = object(body), o["t"] as? String == "reaction" else { return nil }
        if let member = o[answerMember] {
            guard let raw = member as? String, let answer = CountdownAnswer(rawValue: raw), answer.emoji == emoji else { return nil }
            return answer
        }
        return CountdownAnswer.allCases.first { $0.emoji == emoji }
    }

    /// The words people see: `text` without the sender's compatibility line, when the countdown says
    /// how long it is and those units start with "\n⏱". Anything else shows whole.
    public static func display(_ text: String, line: Int?) -> String {
        guard let line else { return text }
        let units = Array(text.utf16)
        guard line < units.count else { return text }
        let tail = Array(units[(units.count - line)...])
        guard let suffix = String(utf16CodeUnits: tail, count: tail.count) as String?, suffix.hasPrefix("\n⏱") else { return text }
        let kept = Array(units[..<(units.count - line)])
        return String(utf16CodeUnits: kept, count: kept.count)
    }

    /// The suffix a sender adds for builds without countdowns, and its UTF-16 length.
    public static func line(_ words: String) -> (suffix: String, units: Int) {
        let suffix = "\n⏱ " + words
        return (suffix, suffix.utf16.count)
    }

    /// The countdown's key: base64url(SHA-256(label ‖ conversation ‖ sender ‖ client)[0:16]), the
    /// name of its reminder, its Live Activity and the server's row.
    public static func key(conversation: ID16, sender: ID16, clientID: ID16) -> String {
        var w = ByteWriter()
        w.label("plain.countdown.v1")
        w.id(conversation)
        w.id(sender)
        w.id(clientID)
        return Base64URL.encode(Crypto.sha256(w.data).raw.prefix(16))
    }
}

/// The shared state of one countdown: a fold in `seq` order over its events. "Ended" is not
/// stored: it is `now ≥ end`, read after the fold.
public enum CountdownTimeline {
    /// The countdown message itself.
    public struct Origin: Equatable, Sendable {
        public let seq: UInt64
        /// The server's `at` of the countdown message, ms.
        public let at: UInt64
        public let durationS: UInt64
        public let sender: ID16

        public init(seq: UInt64, at: UInt64, durationS: UInt64, sender: ID16) {
            self.seq = seq
            self.at = at
            self.durationS = durationS
            self.sender = sender
        }
    }

    public enum Kind: Equatable, Sendable {
        case extend
        case cancel
        /// A newer non-void countdown by the same sender in the same chat, while this one runs. Only
        /// one's own countdown can be replaced.
        case replacedBy
        /// A reaction by `account`: an answer, or nil for any reaction that is not one (it clears).
        case reaction(CountdownAnswer?)
        case unsend
    }

    public struct Event: Equatable, Sendable {
        public let seq: UInt64
        public let at: UInt64
        public let account: ID16
        public let kind: Kind
        /// The reaction's client id, when known (for action outcomes and lifts).
        public let clientID: ID16?
        /// Whether this device wrote the event (for lifts and cross-phone late tie-breaks).
        public let fromThisDevice: Bool

        public init(
            seq: UInt64,
            at: UInt64,
            account: ID16,
            kind: Kind,
            clientID: ID16? = nil,
            fromThisDevice: Bool = false
        ) {
            self.seq = seq
            self.at = at
            self.account = account
            self.kind = kind
            self.clientID = clientID
            self.fromThisDevice = fromThisDevice
        }
    }

    /// The signed-in account's newest counted reaction in the fold. A plain reaction
    /// (`answer == nil`) is recorded too, so `effective` keeps `.fold(seq)` and the cross-phone
    /// late-answer tie-breaks know the exact time.
    public struct OwnAnswerMeta: Equatable, Hashable, Sendable {
        public let answer: CountdownAnswer?
        public let seq: UInt64
        public let at: UInt64
        public let clientID: ID16?
        public let fromThisDevice: Bool

        public init(
            answer: CountdownAnswer?,
            seq: UInt64,
            at: UInt64,
            clientID: ID16? = nil,
            fromThisDevice: Bool = false
        ) {
            self.answer = answer
            self.seq = seq
            self.at = at
            self.clientID = clientID
            self.fromThisDevice = fromThisDevice
        }
    }

    public enum Terminal: Equatable, Sendable { case cancelled, replaced, unsent }

    public enum Phase: Equatable, Sendable { case running, ended, cancelled, replaced, unsent }

    public struct State: Equatable, Sendable {
        /// The end, server ms.
        public var end: UInt64
        public var extensions = 0
        public var terminal: Terminal?
        /// Each answering account's answer, as it stood when the fold stopped taking answers.
        public var answers: [ID16: CountdownAnswer] = [:]
        /// The `seq` of the newest change accepted (for the record and the tests).
        public var lastChangeSeq: UInt64?
        /// Every change the fold accepted, by `seq`: only these are drawn as the change's line.
        public var acceptedChanges: Set<UInt64> = []
        /// Client ids of the reactions the fold counted (used to derive `.landed`).
        public var countedClientIDs: Set<ID16> = []
        /// The newest counted reaction of `ownAccount`, if one was given.
        public var ownAnswerMeta: OwnAnswerMeta?

        public init(
            end: UInt64,
            extensions: Int = 0,
            terminal: Terminal? = nil,
            answers: [ID16: CountdownAnswer] = [:],
            lastChangeSeq: UInt64? = nil,
            acceptedChanges: Set<UInt64> = [],
            countedClientIDs: Set<ID16> = [],
            ownAnswerMeta: OwnAnswerMeta? = nil
        ) {
            self.end = end
            self.extensions = extensions
            self.terminal = terminal
            self.answers = answers
            self.lastChangeSeq = lastChangeSeq
            self.acceptedChanges = acceptedChanges
            self.countedClientIDs = countedClientIDs
            self.ownAnswerMeta = ownAnswerMeta
        }

        public func phase(now: UInt64) -> Phase {
            switch terminal {
            case .cancelled: .cancelled
            case .replaced: .replaced
            case .unsent: .unsent
            case nil: now < end ? .running : .ended
            }
        }

        public func isRunning(now: UInt64) -> Bool { terminal == nil && now < end }
        /// Ms left, 0 once it ended or stopped.
        public func remaining(now: UInt64) -> UInt64 { isRunning(now: now) ? end - now : 0 }
    }

    /// The fold. Events apply in `seq` order, each validated against the state at that point; events
    /// at or below the countdown's `seq` are ignored and duplicates of one `seq` count once.
    public static func fold(_ origin: Origin, events: [Event], ownAccount: ID16? = nil) -> State {
        var state = State(end: origin.at + origin.durationS * 1000)
        var seen = Set<UInt64>()
        for e in events.sorted(by: { $0.seq < $1.seq }) where e.seq > origin.seq && seen.insert(e.seq).inserted {
            if case .unsend = e.kind {
                // The existing unsend rule decided it is valid: it ends the countdown from any state.
                if e.account == origin.sender { state.terminal = .unsent }
                continue
            }
            // Everything else needs a countdown still running at this point.
            guard state.terminal == nil, e.at < state.end else { continue }
            switch e.kind {
            case .extend:
                guard e.account == origin.sender, state.extensions < MessagesRules.countdownMaxExtensions else { continue }
                state.extensions += 1
                state.end += MessagesRules.countdownExtendSeconds * 1000
                state.lastChangeSeq = e.seq
                state.acceptedChanges.insert(e.seq)
            case .cancel:
                guard e.account == origin.sender else { continue }
                state.terminal = .cancelled
                state.lastChangeSeq = e.seq
                state.acceptedChanges.insert(e.seq)
            case .replacedBy:
                guard e.account == origin.sender else { continue }
                state.terminal = .replaced
            case .reaction(let answer):
                // The host has no answer (§13.2).
                guard e.account != origin.sender else { continue }
                if let answer { state.answers[e.account] = answer } else { state.answers[e.account] = nil }
                if let clientID = e.clientID {
                    state.countedClientIDs.insert(clientID)
                }
                if let ownAccount, e.account == ownAccount {
                    state.ownAnswerMeta = OwnAnswerMeta(
                        answer: answer,
                        seq: e.seq,
                        at: e.at,
                        clientID: e.clientID,
                        fromThisDevice: e.fromThisDevice
                    )
                }
            case .unsend:
                break
            }
        }
        return state
    }

    /// One countdown of a chat and its own change/unsend events, passed to `voided(_:)`.
    public struct Entry: Equatable, Sendable {
        public let seq: UInt64
        /// The server's `at` of the countdown message, ms.
        public let at: UInt64
        public let durationS: UInt64
        public let sender: ID16
        /// Change and unsend events for this countdown (`.extend`, `.cancel`, `.unsend`).
        public let events: [Event]
        /// Unsent with no known `seq`: a row from before `countdown.unsent_seq` existed, or an own
        /// unsend the server has not acknowledged. Treated as unsent before any later countdown, so it
        /// never blocks one.
        public let unsentWithoutSeq: Bool

        public init(
            seq: UInt64,
            at: UInt64,
            durationS: UInt64,
            sender: ID16,
            events: [Event] = [],
            unsentWithoutSeq: Bool = false
        ) {
            self.seq = seq
            self.at = at
            self.durationS = durationS
            self.sender = sender
            self.events = events
            self.unsentWithoutSeq = unsentWithoutSeq
        }
    }

    /// Which countdowns in a chat (all senders) are void by the one-running-per-chat rule, in one
    /// pass in `seq` order.
    ///
    /// A countdown `C` is void when an earlier non-void countdown `P` of ANOTHER sender is still
    /// running at `C.at`, judged by `P`'s fold over only `P`'s events with `seq < C.seq`, its own
    /// sender's replacement of `P` before `C` included. A countdown that starts while its own
    /// sender's runs is kept: it replaces that one (`replacedBy`, the same rule the fold applies).
    /// A void countdown never blocks or replaces a later one.
    public static func voided(_ entries: [Entry]) -> Set<UInt64> {
        let maxExtendMs = UInt64(MessagesRules.countdownMaxExtensions) * MessagesRules.countdownExtendSeconds * 1000
        var kept: [Entry] = []
        var void = Set<UInt64>()
        // Each kept countdown's replacement by its sender's next kept one; every replacer here has a
        // `seq` below the countdown being judged.
        var replacer: [UInt64: Event] = [:]
        var lastBySender: [ID16: UInt64] = [:]
        for c in entries.sorted(by: { $0.seq < $1.seq }) {
            var blockedByRunning = false
            for p in kept where !p.unsentWithoutSeq && p.sender != c.sender {
                // Even after all allowed extensions, P already ended at or before C's `at`.
                let (durationMs, durOverflow) = p.durationS.multipliedReportingOverflow(by: 1000)
                if !durOverflow {
                    let (spanMs, spanOverflow) = durationMs.addingReportingOverflow(maxExtendMs)
                    if !spanOverflow {
                        let (maxEnd, endOverflow) = p.at.addingReportingOverflow(spanMs)
                        if !endOverflow, c.at >= maxEnd { continue }
                    }
                }
                let origin = Origin(seq: p.seq, at: p.at, durationS: p.durationS, sender: p.sender)
                var prior = p.events.filter { $0.seq < c.seq }
                if let r = replacer[p.seq] { prior.append(r) }
                if fold(origin, events: prior).isRunning(now: c.at) {
                    blockedByRunning = true
                    break
                }
            }
            if blockedByRunning {
                void.insert(c.seq)
            } else {
                kept.append(c)
                if let p = lastBySender[c.sender] { replacer[p] = Event(seq: c.seq, at: c.at, account: c.sender, kind: .replacedBy) }
                lastBySender[c.sender] = c.seq
            }
        }
        return void
    }

    /// For each kept (non-void) countdown, by `seq`, the `replacedBy` event from its own sender's
    /// next kept countdown. Only the next matters: the fold applies it only while the countdown
    /// still runs. A later unsend of the replacer does not bring the first back: the server ended it
    /// when the replacer came.
    public static func replacers(_ kept: [Entry]) -> [UInt64: Event] {
        var out: [UInt64: Event] = [:]
        var lastBySender: [ID16: UInt64] = [:]
        for n in kept.sorted(by: { $0.seq < $1.seq }) {
            if let p = lastBySender[n.sender] { out[p] = Event(seq: n.seq, at: n.at, account: n.sender, kind: .replacedBy) }
            lastBySender[n.sender] = n.seq
        }
        return out
    }
}
