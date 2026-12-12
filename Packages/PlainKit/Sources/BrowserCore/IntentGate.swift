/// One rule for every piece of work that finishes after a wait (iOS's app-link answer or its
/// arrival timeout, a card's post opening, a page arriving from another app, a late link): it acts
/// only if no newer user request came since it started; otherwise it is dropped quietly, with a
/// signpost. What the window shows always equals the person's last request.
public struct IntentGate: Sendable {
    /// Monotonic counter of user requests in one window.
    public private(set) var generation: UInt64 = 0

    public init() {}

    /// Records a newer user request, invalidating every ticket taken before this call.
    public mutating func request() {
        generation &+= 1
    }

    /// Proof of the intent generation at the moment a deferred piece of work started.
    public struct Ticket: Sendable, Equatable {
        let generation: UInt64
    }

    /// Captures the current generation for work that will finish after a wait.
    public func ticket() -> Ticket {
        Ticket(generation: generation)
    }

    /// True while no newer user request has arrived since `ticket` was taken.
    public func isCurrent(_ ticket: Ticket) -> Bool {
        ticket.generation == generation
    }
}
