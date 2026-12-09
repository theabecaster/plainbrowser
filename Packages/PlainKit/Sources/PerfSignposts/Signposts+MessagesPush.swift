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
    /// Interval: Send (or Try Again) in the Share extension, until every pick is sent or has its
    /// reason: the records, the sealing and the server's answers.
    public static let messagesShareSend: StaticString = "messages.share.send"
    /// Event: Send Later from Plain, after a send that did not go.
    public static let messagesShareLater: StaticString = "messages.share.later"
    /// Event: the Share extension's card closed without sending: Cancel ("cancel"), a tap above
    /// the card ("outside") or a swipe down ("swipe").
    public static let messagesShareDismiss: StaticString = "messages.share.dismiss"
}
