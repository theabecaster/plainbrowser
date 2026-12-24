import Foundation

/// A group's "who has read it" (docs/state-rules.md, "Messages: who has read a group message").
extension Signposts {
    /// The faces under a message were tapped: their list opens (event, with how many).
    public static let messagesSeenList: StaticString = "messages.seen.list"
    /// Faces moved to newer messages as people read on, from the new rows to the faces at rest
    /// (interval, with how many moved).
    public static let messagesSeenMove: StaticString = "messages.seen.move"
    /// This account's read position went into the outbox for a group (event).
    public static let messagesSeenSend: StaticString = "messages.seen.send"
}
