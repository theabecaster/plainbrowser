import Foundation

/// One push in the notification extension: iOS gets exactly one notification for it, and only then
/// may its message's receipt start, so nothing of the receipt can delay, replace or lose what shows.
public final class NotificationHandOver<Content>: @unchecked Sendable {
    private let lock = NSLock()
    private var deliver: ((Content) -> Void)?
    private var work: Task<Void, Never>?
    private let fallback: Content
    /// Closed at the hand-over on either path: no countdown record write, and no hold of its lock,
    /// after it (SharedFileLock).
    private let gate = CountdownWriteGate()

    /// `fallback` shows when iOS ends the time first.
    public init(fallback: Content, deliver: @escaping (Content) -> Void) {
        self.fallback = fallback
        self.deliver = deliver
    }

    /// `tell` runs for the message `make` left in the slot, and only when its notification is the
    /// one iOS got.
    public func start(
        make: @escaping @Sendable (CountdownWriteGate, ShownMessageSlot) async -> Content,
        tell: @escaping @Sendable (ShownMessage) async -> Void
    ) {
        let task = Task {
            let shown = ShownMessageSlot()
            nonisolated(unsafe) let content = await make(gate, shown)
            guard finish(content), let message = shown.message else { return }
            await tell(message)
        }
        lock.withLock { work = task }
    }

    /// About 30 seconds have passed (a slow fetch).
    public func expire() {
        lock.withLock { work }?.cancel()
        _ = finish(fallback)
    }

    /// For tests: everything `start` began is over.
    func ended() async { await lock.withLock { work }?.value }

    /// False when iOS has its notification already.
    private func finish(_ content: Content) -> Bool {
        let handler = lock.withLock {
            defer { deliver = nil }
            return deliver
        }
        // Closing waits only for a record write already inside (milliseconds of file work).
        gate.close()
        guard let handler else { return false }
        handler(content)
        return true
    }
}
