/// One rule for every deferred side-pane change (a late app-link answer, a card's post opening, a
/// zoom ending): it changes the side pane only if no newer pane change came since the work started.
/// Its content (tab, page, post) still opens.
public struct IntentGate: Sendable {
    public private(set) var generation: UInt64 = 0

    public init() {}

    /// Records a newer side-pane change; every ticket taken before is stale.
    public mutating func request() {
        generation &+= 1
    }

    public struct Ticket: Sendable, Equatable {
        let generation: UInt64

        public func predates(_ other: Ticket) -> Bool {
            generation < other.generation
        }
    }

    public func ticket() -> Ticket {
        Ticket(generation: generation)
    }

    public func isCurrent(_ ticket: Ticket) -> Bool {
        ticket.generation == generation
    }
}

/// Deferred work that finishes after a wait and may be answered a second time, late.
///
/// Content (making a tab, loading a page, opening a post) is never dropped: `content` runs once for
/// every non-cancelled item. Only `pane` is gated by `ticket`; a stale one runs `onStale(door)`
/// instead, so the shell can signpost the drop. Work that can time out goes through `timeOut(...)`
/// and `finishLateAnswer(...)`, so a late answer never opens its content twice.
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

    /// Runs `content()` always and `pane()` only while `ticket` is current on `gate`. A no-op once
    /// settled or timed out.
    ///
    /// - Returns: `true` if `pane()` ran.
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

    /// For callers that do not track a timeout phase.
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

    /// As `finish`, for work whose answer has not come: a late answer then resolves the held item
    /// through `finishLateAnswer` instead of opening a second time.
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

    /// Resolves a timed-out item when its late answer arrives; never touches the side pane.
    @discardableResult
    public mutating func finishLateAnswer(_ resolve: () -> Void) -> Bool {
        guard phase == .timedOut else { return false }
        phase = .finished
        resolve()
        return true
    }

    /// Marks the work finished without opening content (an external app claimed the link before the
    /// timeout).
    public mutating func cancelForAppHandoff() {
        phase = .finished
    }
}
