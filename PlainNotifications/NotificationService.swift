import Messages
import UserNotifications

/// Decrypts a message push for display and verifies it against the trust snapshot. It may lower a
/// push's urgency but never raises it, and writes only countdown records. Once the notification is
/// handed over, the message's sender is told that it arrived (`DeliveredReceipts`).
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
            let shown = ShownMessageSlot()
            nonisolated(unsafe) let content = await NotificationPresenter.process(original, gate: gate, shown: shown)
            // Only after the hand-over, so nothing of the receipt can delay or replace what shows.
            guard self?.finish(content) == true, let message = shown.message else { return }
            await DeliveredReceipts.shared.send(message)
        }
    }

    /// About 30 seconds have passed (a slow fetch): the generic row, passive and silent for a
    /// message.
    override func serviceExtensionTimeWillExpire() {
        work?.cancel()
        finish(nil)
    }

    /// False when iOS already has a notification for this push.
    @discardableResult
    private func finish(_ content: UNNotificationContent?) -> Bool {
        let (handler, fallback, gate) = lock.withLock {
            defer { deliver = nil }
            return (deliver, self.fallback, self.gate)
        }
        // Closing waits only for a record write already inside (milliseconds of file work).
        gate?.close()
        guard let handler, let content = content ?? fallback else { return false }
        handler(content)
        return true
    }
}
