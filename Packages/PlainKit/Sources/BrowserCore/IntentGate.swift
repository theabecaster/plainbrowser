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
