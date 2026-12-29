import Messages
import UserNotifications

/// The Notification Service Extension (docs/research/messages-notifications.md §4): it decrypts a
/// message push for display, verifies it against the trust snapshot, may lower its urgency and
/// never raises it, and writes nothing. A thin wrapper: the procedure is PlainKit's
/// `NotificationProcessor` and `NotificationPresenter`.
final class NotificationService: UNNotificationServiceExtension, @unchecked Sendable {
    private let lock = NSLock()
    private var deliver: ((UNNotificationContent) -> Void)?
    private var fallback: UNNotificationContent?
    private var work: Task<Void, Never>?
    /// This request's countdown record gate, closed at the hand-back on either path: no record
    /// write, and no hold of its lock, after it (SharedFileLock).
    private var gate: CountdownWriteGate?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        nonisolated(unsafe) let original = request.content
        nonisolated(unsafe) let handler = contentHandler
        let gate = CountdownWriteGate()
        lock.withLock {
            deliver = handler
            fallback = NotificationPresenter.unopened(original)
            self.gate = gate
        }
        work = Task { [weak self] in
            nonisolated(unsafe) let content = await NotificationPresenter.process(original, gate: gate)
            self?.finish(content)
        }
    }

    /// About 30 seconds have passed (a slow fetch): the generic row, passive and silent for a
    /// message, as its push asked for a friend request.
    override func serviceExtensionTimeWillExpire() {
        work?.cancel()
        finish(nil)
    }

    /// Calls the handler once, with `content` or the fallback.
    private func finish(_ content: UNNotificationContent?) {
        let (handler, fallback, gate) = lock.withLock {
            defer { deliver = nil }
            return (deliver, self.fallback, self.gate)
        }
        // Closing waits only for a record write already inside (milliseconds of file work).
        gate?.close()
        guard let handler, let content = content ?? fallback else { return }
        handler(content)
    }
}
