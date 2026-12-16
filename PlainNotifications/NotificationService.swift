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

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        nonisolated(unsafe) let original = request.content
        nonisolated(unsafe) let handler = contentHandler
        lock.withLock {
            deliver = handler
            fallback = NotificationPresenter.unopened(original)
        }
        work = Task { [weak self] in
            nonisolated(unsafe) let content = await NotificationPresenter.process(original)
            self?.finish(content)
        }
    }

    /// About 30 seconds have passed (a slow fetch): the generic row, passive and silent.
    override func serviceExtensionTimeWillExpire() {
        work?.cancel()
        // No countdown card record write may hold its lock past the hand-back (SharedFileLock):
        // closing waits only for one already inside, milliseconds.
        CountdownWriteGate.closeAll()
        finish(nil)
    }

    /// Calls the handler once, with `content` or the fallback.
    private func finish(_ content: UNNotificationContent?) {
        let (handler, fallback) = lock.withLock {
            defer { deliver = nil }
            return (deliver, self.fallback)
        }
        guard let handler, let content = content ?? fallback else { return }
        handler(content)
    }
}
