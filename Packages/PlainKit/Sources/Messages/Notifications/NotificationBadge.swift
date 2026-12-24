import Foundation

/// What the app icon's badge and Plain's delivered rows should be for one account state
/// (notifications spec §5, "Badge"). Pure, so the rule is tested without iOS.
///
/// The badge is the signed-in account's unread messages, nothing else. A device with no account
/// on it (signed out, deleted, the session ended elsewhere, banned) shows no badge and keeps no
/// row: what it showed belonged to an account that is no longer here, and nothing on this
/// device can read or answer it.
public enum NotificationBadge: Equatable, Sendable {
    /// Leave the badge as it is: the engine has not caught up with the server yet, so the last
    /// push's badge is the better number (or the account is still loading or setting up).
    case leave
    /// Set the badge to this count.
    case set(Int)
    /// Badge 0 and every delivered row removed.
    case clear

    public static func rule(account: MessagesAccountState, connection: MessagesConnection, unread: Int) -> NotificationBadge {
        switch account {
        case .ready:
            connection == .connected ? .set(max(0, unread)) : .leave
        case .signedOut, .signInAgain, .banned:
            .clear
        case .loading, .needsHandle, .settingUp, .updateRequired:
            .leave
        }
    }

    /// Quarantine-aware badge rule: while a remembered Sign Out quarantines the current session
    /// (showing `.loading` while Sign Out finishes), treat the account as signed out and clear
    /// the app badge and delivered rows immediately (round 15, item 2).
    public static func rule(
        account: MessagesAccountState, connection: MessagesConnection, unread: Int, signOutQuarantined: Bool
    ) -> NotificationBadge {
        if signOutQuarantined { return .clear }
        return rule(account: account, connection: connection, unread: unread)
    }
}
