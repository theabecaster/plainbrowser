import Foundation

// Countdowns on messages (docs/research/chat-timer-plan.md §5.1, §13, §14): the body members, the
// countdown's key, the compatibility line, and `CountdownTimeline`, the one fold every phone runs
// over the encrypted events. Nothing here touches the store, the clock or the system.

extension MessagesRules {
    /// A countdown's length in seconds (§5.1): at least a minute, at most 4 hours, so 3
    /// extensions and the 15-minute settle still end inside a Live Activity's 8 hours.
    public static let countdownMinSeconds: UInt64 = 60
    public static let countdownMaxSeconds: UInt64 = 14_400
    /// "+5 Min": exactly 300 s, at most 3 times (§4.5).
    public static let countdownExtendSeconds: UInt64 = 300
    public static let countdownMaxExtensions = 3
    /// Per sender per chat: at most 4 countdowns with `at` in any 3,600 s (§14 L3). Every phone
    /// counts the non-void countdowns it holds, so the fifth is plain text everywhere it shows.
    public static let countdownsPerHour = 4
    public static let countdownCapWindowMs: UInt64 = hourMs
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

    /// In or Late ask for the reminder at zero (owner, 2026-12-09, D2).
    public var asksForReminder: Bool { self != .out }
}

/// What a body says about countdowns, read defensively from its raw bytes: a member of the wrong
/// shape makes only the countdown void, never the message (§14 T6). The protocol's own JSON rules
/// (strict parsing, no fractions anywhere) already ran in `Body.parse`.
public enum CountdownBody {
    public static let member = "countdown"
    public static let changeMember = "countdown_change"
    public static let answerMember = "answer"

    /// A `countdown` member: its length and the compatibility line's UTF-16 length (§14 T25).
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
        // A body with both a countdown and a change is neither (code review B2 #1): one message
        // never starts one countdown and moves another at the same place in the order.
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

    /// The change a `text` body carries, or nil. A change has no `mentions`, exactly one of
    /// `add_s` (300) and `cancel` (true), and a target id; the reply header is checked by the
    /// caller, which knows the envelope.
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

    /// The answer a `reaction` body carries: only with its own emoji and not a removal (§5.1).
    public static func answer(inBody body: Data, emoji: String, remove: Bool) -> CountdownAnswer? {
        guard !remove, let o = object(body), o["t"] as? String == "reaction", let raw = o[answerMember] as? String,
              let answer = CountdownAnswer(rawValue: raw), answer.emoji == emoji
        else { return nil }
        return answer
    }

    /// The words people see (§14 G10, T25): `text` without the sender's compatibility line, when
    /// the countdown says how long it is and those units start with "\n⏱". Anything else shows whole.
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

    /// The countdown's key (§5.1): base64url(SHA-256(label ‖ conversation ‖ sender ‖ client)[0:16]),
    /// the name of its reminder, its Live Activity and (tier B) the server's row.
    public static func key(conversation: ID16, sender: ID16, clientID: ID16) -> String {
        var w = ByteWriter()
        w.label("plain.countdown.v1")
        w.id(conversation)
        w.id(sender)
        w.id(clientID)
        return Base64URL.encode(Crypto.sha256(w.data).raw.prefix(16))
    }
}

/// The shared state of one countdown (§13): a fold in `seq` order over its events. "Ended" is not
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
        /// A newer non-void countdown by the same sender in the same chat.
        /// No longer produced by the engine since 2026-12-14 (one running countdown per chat; a
        /// second while one runs is void instead of replacing it); kept so old stored data and the
        /// model still compile.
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
        /// Client ID of the reaction/event when available (used to derive action outcomes & lifts).
        public let clientID: ID16?
        /// Whether this event was authored by this device (used for lift & cross-phone late tie-breaks).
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

    /// Metadata of the signed-in account's newest counted reaction in the fold (§13.2).
    /// Recorded for every counted reaction by `ownAccount`, including a plain reaction (`answer == nil`),
    /// so `effective` preserves `.fold(seq)` and cross-phone late-answer tie-breaks know the exact time.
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

    /// `.replaced` is no longer produced by the engine since 2026-12-14 (one running countdown per
    /// chat); kept so old stored data and the model still compile.
    public enum Terminal: Equatable, Sendable { case cancelled, replaced, unsent }

    /// `.replaced` is no longer produced by the engine since 2026-12-14; kept so old stored data
    /// and the model still compile.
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
        /// Client IDs of reaction events that the fold actually counted (used to derive `.landed`).
        public var countedClientIDs: Set<ID16> = []
        /// Metadata of `ownAccount`'s latest counted reaction in this fold, if `ownAccount` was supplied.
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

    /// The fold. Events are applied in `seq` order; each is validated against the state the fold
    /// holds at that point (§13.1, §13.2); events at or below the countdown's `seq` and duplicates
    /// of one `seq` count once.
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

    /// Which countdowns of one sender in one chat are void by the hourly cap (§14 L3), given every
    /// countdown that is otherwise valid, as (`seq`, `at`). In `seq` order, a countdown is void when
    /// the sender already has `countdownsPerHour` non-void ones with `at` in the window before its own.
    public static func overCap(_ countdowns: [(seq: UInt64, at: UInt64)]) -> Set<UInt64> {
        var kept: [UInt64] = []
        var void = Set<UInt64>()
        for c in countdowns.sorted(by: { $0.seq < $1.seq }) {
            let from = c.at >= MessagesRules.countdownCapWindowMs ? c.at - MessagesRules.countdownCapWindowMs : 0
            let inWindow = kept.filter { $0 > from && $0 <= c.at }.count
            if inWindow >= MessagesRules.countdownsPerHour { void.insert(c.seq) } else { kept.append(c.at) }
        }
        return void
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
        /// Legacy rows stored as unsent before `countdown.unsent_seq` existed (or an own unsend
        /// not yet acknowledged by the server): treated as unsent before any later countdown, so
        /// they never block one, while still counting toward the sender's hourly cap if non-void.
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

    /// Which countdowns in a chat (all senders) are void, combining the one-running-per-chat rule
    /// (owner, 2026-12-14) and the per-sender hourly cap (§14 L3) in one pass in `seq` order.
    ///
    /// A countdown `C` is void when:
    /// 1. any earlier non-void countdown `P` in the same chat is still running at `C.at`, judged by
    ///    `P`'s fold over only `P`'s events with `seq < C.seq` (`terminal == nil && C.at < P.end`);
    ///    or
    /// 2. `C.sender` already has `countdownsPerHour` earlier-seq non-void countdowns in this chat
    ///    with `at` after `C.at - countdownCapWindowMs` (no upper bound: see the body).
    ///
    /// A countdown void by either rule counts toward neither rule afterwards: void countdowns never
    /// block later ones and never count toward the hourly cap.
    public static func voided(_ entries: [Entry]) -> Set<UInt64> {
        let maxExtendMs = UInt64(MessagesRules.countdownMaxExtensions) * MessagesRules.countdownExtendSeconds * 1000
        var kept: [Entry] = []
        var keptBySender: [ID16: [UInt64]] = [:]
        var void = Set<UInt64>()
        for c in entries.sorted(by: { $0.seq < $1.seq }) {
            var blockedByRunning = false
            for p in kept where !p.unsentWithoutSeq {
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
                let prior = p.events.filter { $0.seq < c.seq }
                if fold(origin, events: prior).isRunning(now: c.at) {
                    blockedByRunning = true
                    break
                }
            }
            let from = c.at >= MessagesRules.countdownCapWindowMs ? c.at - MessagesRules.countdownCapWindowMs : 0
            // Every earlier-seq start inside the hour counts, even one whose `at` is later than
            // C's: the server stamps `at` before it takes the conversation's lock, so `seq` and
            // `at` can disagree by a hair, and the server counts every logged start since the
            // cutoff with no upper bound.
            let inWindow = (keptBySender[c.sender] ?? []).filter { $0 > from }.count
            let overHourCap = inWindow >= MessagesRules.countdownsPerHour
            if blockedByRunning || overHourCap {
                void.insert(c.seq)
            } else {
                kept.append(c)
                keptBySender[c.sender, default: []].append(c.at)
            }
        }
        return void
    }
}
