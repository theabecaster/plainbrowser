@testable import Messages
import Observation
import XCTest

/// Verifies `MessagesNotifications.apply()` end-to-end inside the hosted app, where
/// `UNUserNotificationCenter.current()` is available (calling `apply()` on a ready service
/// crashes the unhosted package xctest runner when it reaches `registerIfAuthorized()`).
@MainActor
final class MessagesBadgeRestoreTests: XCTestCase {
    private final class FakeBadgeCenter: BadgeCenter {
        var calls: [String] = []
        func setBadge(_ count: Int) { calls.append("badge \(count)") }
        func removeAllRows() { calls.append("rows") }
    }

    @MainActor
    private final class ReadyWaiter {
        private let service: MessagesService
        private var expectation: XCTestExpectation?

        init(service: MessagesService, expectation: XCTestExpectation) {
            self.service = service
            self.expectation = expectation
        }

        func start() {
            observe()
        }

        func stop() {
            expectation = nil
        }

        private func observe() {
            guard expectation != nil else { return }
            let isReady = withObservationTracking {
                let accountReady = service.account.isReady
                let connected = service.connection == .connected
                let twoUnread = service.unreadCount == 2
                let notQuarantined = !service.isSignOutQuarantined
                return accountReady && connected && twoUnread && notQuarantined
            } onChange: { [weak self] in
                Task { @MainActor in
                    self?.observe()
                }
            }
            if isReady, let ready = expectation {
                expectation = nil
                ready.fulfill()
            }
        }
    }

    func testApplySetsBadgeOnReadyServiceWithTwoUnreadAndNoQuarantine() async throws {
        let service = MessagesService.preview()
        // `PreviewBackend` delivers its initial `.ready`, `.connected`, and 2-unread state
        // asynchronously through the service's event stream.
        let ready = expectation(description: "preview service ready with 2 unread and no quarantine")
        let waiter = ReadyWaiter(service: service, expectation: ready)
        defer { waiter.stop() }
        waiter.start()
        await fulfillment(of: [ready], timeout: 10)
        waiter.stop()

        XCTAssertTrue(service.account.isReady)
        XCTAssertEqual(service.connection, .connected)
        XCTAssertEqual(service.unreadCount, 2)
        XCTAssertFalse(service.isSignOutQuarantined)

        let badgeCenter = FakeBadgeCenter()
        let notifications = MessagesNotifications(
            service: service,
            secrets: nil,
            environment: nil,
            outbox: nil,
            registerForRemote: {},
            keepAlive: { {} },
            open: { _ in },
            badgeCenter: badgeCenter
        )
        notifications.apply()
        XCTAssertEqual(badgeCenter.calls, ["badge 2"])
    }
}
