import Messages
import UserNotifications

/// Decrypts a message push for display and verifies it against the trust snapshot. It may lower a
/// push's urgency but never raises it, and writes only countdown records. Once the notification is
/// handed over, the message's sender is told that it arrived (`DeliveredReceipts`).
final class NotificationService: UNNotificationServiceExtension, @unchecked Sendable {
    private let lock = NSLock()
    private var handOver: NotificationHandOver<UNNotificationContent>?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        nonisolated(unsafe) let original = request.content
        let handOver = NotificationHandOver(fallback: NotificationPresenter.unopened(original), deliver: contentHandler)
        lock.withLock { self.handOver = handOver }
        handOver.start(
            make: { gate, shown in await NotificationPresenter.process(original, gate: gate, shown: shown) },
            tell: { await DeliveredReceipts.shared.send($0) }
        )
    }

    /// The generic row, passive and silent for a message.
    override func serviceExtensionTimeWillExpire() {
        lock.withLock { handOver }?.expire()
    }
}
