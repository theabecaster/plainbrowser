import Foundation
import Messages

nonisolated extension MessageItem.Notice {
    /// A group's notice row as one sentence: who did what, "you" for this account. The chat's line
    /// and the report sheet's row of a reported group line (report-gaps) say the same.
    public func line(by actor: MessageItem.Sender) -> String {
        let who = actor.shownName
        func names(_ people: [MessageItem.Sender]) -> String {
            let shown = people.map { $0.isMe ? String(localized: "you") : $0.shownName }
            return ListFormatter.localizedString(byJoining: shown)
        }
        switch self {
        case .created:
            return actor.isMe ? String(localized: "You created the group.") : String(localized: "\(who) created the group.")
        case .added(let people):
            return actor.isMe ? String(localized: "You added \(names(people)).") : String(localized: "\(who) added \(names(people)).")
        case .removed(let people):
            return actor.isMe ? String(localized: "You removed \(names(people)).") : String(localized: "\(who) removed \(names(people)).")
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
