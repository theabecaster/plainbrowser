@testable import Messages
import Testing

/// The app icon's badge (notifications spec §5).
@Suite struct NotificationBadgeTests {
    static let me = MessagesAccount(id: "a1", handle: "me", memberNumber: 1)

    @Test func aReadyAccountShowsItsUnreadOnceCaughtUp() {
        #expect(NotificationBadge.rule(account: .ready(Self.me), connection: .connected, unread: 3) == .set(3))
        #expect(NotificationBadge.rule(account: .ready(Self.me), connection: .connected, unread: 0) == .set(0))
        // Not caught up yet: the last push's badge stands.
        #expect(NotificationBadge.rule(account: .ready(Self.me), connection: .connecting, unread: 0) == .leave)
        #expect(NotificationBadge.rule(account: .ready(Self.me), connection: .offline, unread: 5) == .leave)
    }

    @Test func noAccountHereClearsTheBadgeAndTheRows() {
        // Whatever the connection and whatever count was left.
        for state: MessagesAccountState in [.signedOut, .signInAgain, .banned] {
            for connection: MessagesConnection in [.offline, .connecting, .connected] {
                #expect(NotificationBadge.rule(account: state, connection: connection, unread: 1) == .clear)
            }
        }
    }

    @Test func aStateStillOnItsWayLeavesTheBadge() {
        for state: MessagesAccountState in [.loading, .needsHandle(Self.me), .settingUp(Self.me), .updateRequired] {
            #expect(NotificationBadge.rule(account: state, connection: .connected, unread: 2) == .leave)
        }
    }
}
