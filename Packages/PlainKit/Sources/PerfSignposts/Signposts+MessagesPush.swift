/// Messages: notifications and the Share extension (docs/state-rules.md, "Messages: notifications
/// and sharing").
extension Signposts {
    /// Interval: Reply on a notification, from the text arriving to the message handed to the
    /// outbox and accepted (or the wait ending).
    public static let messagesNotificationReply: StaticString = "messages.notification.reply"
    /// Event: a tap on a message notification opened its conversation.
    public static let messagesNotificationOpen: StaticString = "messages.notification.open"
    /// Interval: the Share extension appearing, until its recipients are on screen.
    public static let messagesShareOpen: StaticString = "messages.share.open"
    /// Interval: Send in the Share extension, until every handoff record is published.
    public static let messagesShareSend: StaticString = "messages.share.send"
}
