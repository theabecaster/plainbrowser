import Foundation
import Messages

nonisolated extension MessageItem.Notice {
    /// A group's notice row as one sentence: who did what, "you" for this account. The chat's line
    /// and the report sheet's row of a reported group line (report-gaps) say the same.
    public func line(by actor: MessageItem.Sender) -> String {
        let who = actor.shownName
        // A list that holds this account names "you" where it stands ("Ana added Ben, you, and
        // Cy."). Each name is its own key so Spanish can mark the object ("a Ben, a ti y a Cy").
        func names(_ people: [MessageItem.Sender]) -> String {
            ListFormatter.localizedString(byJoining: people.map(\.shownName))
        }
        func withYou(_ people: [MessageItem.Sender]) -> String {
            ListFormatter.localizedString(byJoining: people.map {
                $0.isMe
                    ? String(localized: "group.list.you", defaultValue: "you", comment: "This account in a list of people added to or removed from a group")
                    : String(localized: "group.list.person", defaultValue: "\($0.shownName)", comment: "A person in a list that also names this account (\"you\")")
            })
        }
        switch self {
        case .created:
            return actor.isMe ? String(localized: "You created the group.") : String(localized: "\(who) created the group.")
        case .added(let people):
            guard people.contains(where: \.isMe) else {
                return actor.isMe ? String(localized: "You added \(names(people)).") : String(localized: "\(who) added \(names(people)).")
            }
            if actor.isMe { return String(localized: "You added \(withYou(people)).") }
            if people.count == 1 { return String(localized: "\(who) added you.") }
            return String(
                localized: "group.added.withYou", defaultValue: "\(who) added \(withYou(people)).",
                comment: "A person added this account and others to a group; the list names \"you\" in place"
            )
        case .removed(let people):
            guard people.contains(where: \.isMe) else {
                return actor.isMe ? String(localized: "You removed \(names(people)).") : String(localized: "\(who) removed \(names(people)).")
            }
            if actor.isMe { return String(localized: "You removed \(withYou(people)).") }
            if people.count == 1 { return String(localized: "\(who) removed you.") }
            return String(
                localized: "group.removed.withYou", defaultValue: "\(who) removed \(withYou(people)).",
                comment: "A person removed this account and others from a group; the list names \"you\" in place"
            )
        case .left:
            return actor.isMe ? String(localized: "You left the group.") : String(localized: "\(who) left the group.")
        case .renamed(let name?):
            return actor.isMe ? String(localized: "You named the group “\(name)”.") : String(localized: "\(who) named the group “\(name)”.")
        case .renamed(nil):
            return actor.isMe ? String(localized: "You removed the group's name.") : String(localized: "\(who) removed the group's name.")
        case .photoChanged(removed: false):
            return actor.isMe ? String(localized: "You changed the group photo.") : String(localized: "\(who) changed the group photo.")
        case .photoChanged(removed: true):
            return actor.isMe ? String(localized: "You removed the group photo.") : String(localized: "\(who) removed the group photo.")
        case .keyChanged(let change):
            // Shown as its own row (`ChatKeyChangeCell`); this is its words anywhere else.
            if change.isQuiet {
                return change.isDevicesOnly ? String(localized: "\(who)'s devices changed.") : String(localized: "\(who)'s key changed.")
            }
            return change.isPending
                ? (change.isDevicesOnly ? String(localized: "\(who)'s devices changed.") : String(localized: "\(who)'s identity changed."))
                : (change.isDevicesOnly ? String(localized: "You accepted \(who)'s devices.") : String(localized: "You accepted \(who)'s new key."))
        }
    }
}
