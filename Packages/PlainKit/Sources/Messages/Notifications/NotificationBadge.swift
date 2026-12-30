import Foundation

/// What the app icon's badge and Plain's delivered rows should be for one account state.
///
/// The badge is the signed-in account's unread messages, nothing else. A device with no account on
/// it shows no badge and keeps no row: nothing here can read or answer it.
public enum NotificationBadge: Equatable, Sendable {
    /// The engine has not caught up with the server yet, so the last push's badge is the better
    /// number.
    case leave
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

    /// While a remembered Sign Out quarantines the session, the account counts as signed out.
    public static func rule(
        account: MessagesAccountState, connection: MessagesConnection, unread: Int, signOutQuarantined: Bool
    ) -> NotificationBadge {
        if signOutQuarantined { return .clear }
        return rule(account: account, connection: connection, unread: unread)
    }
}
