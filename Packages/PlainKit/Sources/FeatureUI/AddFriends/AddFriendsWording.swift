import Foundation
import MessagesCore
import Nearby

/// Every string of Add Friends (docs/research/add-friends-redesign.md §3.7). "Username" is the
/// word the user sees; the code keeps `handle`.
nonisolated enum AddFriendsWording {
    static let title = String(localized: "Add Friends")
    static let username = String(localized: "Username")
    static let friendRequests = String(localized: "Friend Requests")
    static let nearby = String(localized: "Nearby")
    static let inPerson = String(localized: "In Person")
    static let requestedSection = String(localized: "addFriends.section.requested", defaultValue: "Requested", comment: "Add Friends section header: the people you sent a friend request to")

    static let add = String(localized: "Add")
    static let accept = String(localized: "Accept")
    static let join = String(localized: "Join")
    static let message = String(localized: "addFriends.message", defaultValue: "Message", comment: "Button: opens a chat with this person (a verb)")
    /// The row buttons' VoiceOver labels: the action and whom it is for.
    static func addLabel(_ name: String) -> String { String(localized: "Add \(name)", comment: "VoiceOver: a button that sends this person a friend request") }
    static func acceptLabel(_ name: String) -> String { String(localized: "Accept \(name)", comment: "VoiceOver: a button that accepts this person's or group's request") }
    static func joinLabel(_ group: String) -> String { String(localized: "Join \(group)", comment: "VoiceOver: a button that joins this group") }
    /// Message's VoiceOver label on a request: whom it opens a chat with.
    static func messageLabel(_ name: String) -> String { String(localized: "Message \(name)", comment: "VoiceOver: a button that opens a chat with this person (a verb)") }
    static let open = String(localized: "Open")
    static let unblock = String(localized: "Unblock")
    static let tryAgain = String(localized: "Try Again")
    static let delete = String(localized: "Delete")
    static let report = String(localized: "Report…")
    static func block(_ handle: String) -> String { String(localized: "Block @\(handle)") }
    static let more = String(localized: "More")

    /// A row's state after Add, Accept or Join.
    static let requested = String(localized: "Requested")
    static let friends = String(localized: "Friends")
    static let joined = String(localized: "Joined")

    static func showAll(_ count: Int) -> String { String(localized: "Show All (\(count))") }
    static func requestCount(_ count: Int) -> String {
        String(localized: "\(count) friend requests")
    }

    static let showMyCode = String(localized: "Show My Code")
    static let scanCode = String(localized: "Scan Code")
    static let scanTheirCode = String(localized: "Scan Their Code")
    static let shareMyLink = String(localized: "Share My Link")
    static let myCodeHint = String(localized: "Have a friend scan this with Plain or their Camera.")
    static func scannedYourCode(_ name: String) -> String { String(localized: "\(name) scanned your code") }

    static let checking = String(localized: "Checking…")
    static func noAccount(_ handle: String) -> String { String(localized: "No account found for @\(handle).") }
    static let thatsYou = String(localized: "That's you.")
    static func couldntLookUp(_ handle: String) -> String { String(localized: "Couldn't look up @\(handle).") }
    static func couldntAdd(_ handle: String) -> String { String(localized: "Couldn't add @\(handle).") }
    /// A scanned Accept that went through without its check: friends, not verified.
    static func couldntVerify(_ handle: String) -> String { String(localized: "Added @\(handle), but couldn't check their code. Scan it again.") }
    static func notReady(_ handle: String) -> String { String(localized: "@\(handle) can't get messages yet.") }
    static func blocked(_ handle: String) -> String { String(localized: "You blocked @\(handle).") }

    static let nearbyAsk = String(localized: "See people nearby")
    static let nearbyAskDetail = String(localized: "You see each other while you both have Add Friends open.")
    static let turnOn = String(localized: "Turn On")
    static let turnOff = String(localized: "Turn Off")
    static let nearbyVisible = String(localized: "Visible to people nearby with Add Friends open.")
    static let looking = String(localized: "Looking…")
    static let nobodyYet = String(localized: "No one nearby yet.")
    static let lookingHint = String(localized: "Ask them to open Add Friends, on the same Wi-Fi or close by.")
    static let localNetworkMore = String(localized: "To find more people nearby, allow Local Network in Settings.")
    static let wifiOff = String(localized: "Turn on Wi-Fi to find people nearby.")
    static let localNetworkOff = String(localized: "Local Network is off for Plain.")
    static let openSettings = String(localized: "Open Settings")

    /// The line under Nearby when looking failed.
    static func nearbyFailed(_ failure: NearbySession.Failure) -> String {
        switch failure {
        case .offline: String(localized: "You're offline. Looking starts again when you're connected.")
        case .busy: String(localized: "Too many tries. Try again in a few minutes.")
        case .other: String(localized: "Couldn't look for people nearby.")
        }
    }

    /// "Sam invited you to Climbing Saturdays": a group invite names who and what.
    static func invited(_ who: String, to group: String?) -> String {
        if let group, !group.isEmpty { return String(localized: "\(who) invited you to \(group)") }
        return String(localized: "\(who) invited you to a group")
    }

    /// "Add @ben": New Message's last row and a comment's menu.
    static func addHandle(_ handle: String) -> String { String(localized: "Add @\(handle)") }

    /// "@ben · 2 days ago" under someone asked earlier.
    static func askedLine(_ handle: String, at date: Date, now: Date = Date()) -> String {
        "@\(handle) · \(relative.localizedString(for: date, relativeTo: now))"
    }

    /// "@ben · Requested", "@ana · Friends".
    static func stateLine(_ handle: String, _ state: String) -> String { "@\(handle) · \(state)" }

    /// A person as Add Friends names them: the name they set, else "@username".
    static func name(_ name: String?, handle: String) -> String {
        ShownName.given(name) ?? "@" + handle
    }

    /// The line under that name: "@username" under a name, then where things stand ("@ben ·
    /// Requested"); without a name the username is already the title, so only the state shows.
    static func line(_ name: String?, handle: String, state: String? = nil) -> String? {
        let named = ShownName.given(name) != nil
        switch (named, state) {
        case (true, nil): return "@" + handle
        case (true, let state?): return stateLine(handle, state)
        case (false, let state): return state
        }
    }

    nonisolated(unsafe) private static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()
}

#if canImport(UIKit)
import UIKit
#endif

/// One VoiceOver announcement for an outcome that changed a row in place.
@MainActor
func announceToVoiceOver(_ text: String) {
    #if canImport(UIKit)
    UIAccessibility.post(notification: .announcement, argument: text)
    #endif
}
