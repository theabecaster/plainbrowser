/// One rule for every deferred side-pane change (a late app-link answer or arrival timeout, a
/// card's post opening, a zoom ending, a notification open): it changes the side pane only if no
/// newer pane change came since the work started; otherwise its pane effect is dropped quietly,
/// with a signpost, while its content (tab, page, post) still opens. What the side pane shows
/// always equals the person's last pane request.
public struct IntentGate: Sendable {
    /// Monotonic counter of side-pane changes in one window.
    public private(set) var generation: UInt64 = 0

    public init() {}

    /// Records a newer side-pane change, invalidating every ticket taken before this call.
    public mutating func request() {
        generation &+= 1
    }

    /// Proof of the intent generation at the moment a deferred piece of work started.
    public struct Ticket: Sendable, Equatable {
        let generation: UInt64

        /// True when this ticket was captured strictly before `other`.
        public func predates(_ other: Ticket) -> Bool {
            generation < other.generation
        }
    }

    /// Captures the current generation for work that will finish after a wait.
    public func ticket() -> Ticket {
        Ticket(generation: generation)
    }

    /// True while no newer side-pane change has arrived since `ticket` was taken.
    public func isCurrent(_ ticket: Ticket) -> Bool {
        ticket.generation == generation
    }
}

/// Completion policy for deferred work that finishes after a wait (a late app-link answer or
/// arrival timeout, a card's post opening, dropped links, queued commands, notifications, Passport
/// dismissal).
///
/// Content (making a tab, loading a page, opening a post, selecting a conversation) is never
/// dropped: `content` always runs once for every non-cancelled item. Only the side-pane effect
/// (`pane`) is gated by `ticket`: it runs if and only if `ticket` is still current on `gate`;
/// otherwise `onStale(door)` runs so the shell can signpost the drop.
///
/// Work that can time out before a late second answer arrives (such as an app-link check) moves
/// through `timeOut(...)` and `finishLateAnswer(...)`, preventing a late answer from double-opening
/// content or touching the side pane a second time.
public struct LateWork: Sendable {
    public enum Phase: Sendable, Equatable {
        case pending
        case timedOut
        case finished
    }

    public let ticket: IntentGate.Ticket
    public private(set) var phase: Phase = .pending

    public init(ticket: IntentGate.Ticket) {
        self.ticket = ticket
    }

    /// Runs one-shot deferred work at most once: applies `pane()` only if `ticket` is still
    /// current on `gate` (else invokes `onStale(door)`), and ALWAYS invokes `content()`.
    /// Calling `finish` again after completion or timeout is a no-op so a late second answer
    /// cannot double-open content.
    /// - Returns: `true` if `pane()` ran, `false` if dropped or already settled.
    @discardableResult
    public mutating func finish(
        gate: IntentGate,
        content: () -> Void,
        pane: () -> Void,
        door: StaticString,
        onStale: (StaticString) -> Void = { _ in }
    ) -> Bool {
        guard phase == .pending else { return false }
        phase = .finished
        let current = gate.isCurrent(ticket)
        if current {
            pane()
        } else {
            onStale(door)
        }
        content()
        return current
    }

    /// One-shot convenience for callers that do not track a timeout phase.
    @discardableResult
    public static func finish(
        ticket: IntentGate.Ticket,
        gate: IntentGate,
        content: () -> Void,
        pane: () -> Void,
        door: StaticString,
        onStale: (StaticString) -> Void = { _ in }
    ) -> Bool {
        var work = LateWork(ticket: ticket)
        return work.finish(gate: gate, content: content, pane: pane, door: door, onStale: onStale)
    }

    /// Timeout fallback: applies `pane()` only if `ticket` is still current on `gate` (else
    /// invokes `onStale(door)`), and ALWAYS invokes `content()` to show the held content once.
    /// Moves to `.timedOut` so a late answer resolves the held item via `finishLateAnswer` instead
    /// of opening a second time.
    @discardableResult
    public mutating func timeOut(
        gate: IntentGate,
        content: () -> Void,
        pane: () -> Void,
        door: StaticString,
        onStale: (StaticString) -> Void = { _ in }
    ) -> Bool {
        guard phase == .pending else { return false }
        phase = .timedOut
        let current = gate.isCurrent(ticket)
        if current {
            pane()
        } else {
            onStale(door)
        }
        content()
        return current
    }

    /// Resolves a timed-out item when its late answer arrives. Runs `resolve()` at most once and
    /// never touches the side pane again; a no-op unless `phase == .timedOut`.
    @discardableResult
    public mutating func finishLateAnswer(_ resolve: () -> Void) -> Bool {
        guard phase == .timedOut else { return false }
        phase = .finished
        resolve()
        return true
    }

    /// Marks the work finished without opening content (for example, an external app claimed the
    /// link before timeout). Any later `finish` or `timeOut` call becomes a no-op.
    public mutating func cancelForAppHandoff() {
        phase = .finished
    }
}
