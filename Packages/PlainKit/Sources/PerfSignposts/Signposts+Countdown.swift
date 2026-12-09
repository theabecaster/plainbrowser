import Foundation

/// Countdowns on messages (docs/research/chat-timer-plan.md §5.2; docs/state-rules.md,
/// "Messages: countdowns").
extension Signposts {
    /// A countdown was put on the message in the composer: the hold on Send or + › Countdown
    /// (event, with the way and the minutes).
    public static let messagesCountdownAttach: StaticString = "messages.countdown.attach"
    /// The hold on Send, from the press to its menu on screen (interval).
    public static let messagesCountdownHold: StaticString = "messages.countdown.hold"
    /// A message with a countdown went into the outbox (event).
    public static let messagesCountdownSend: StaticString = "messages.countdown.send"
    /// An answer: In, Late, Can't or taken back, from the bubble, the menu or a notification
    /// (event, with where).
    public static let messagesCountdownAnswer: StaticString = "messages.countdown.answer"
    /// The sender's +5 Min (event).
    public static let messagesCountdownExtend: StaticString = "messages.countdown.extend"
    /// The sender's Cancel Countdown (event).
    public static let messagesCountdownCancel: StaticString = "messages.countdown.cancel"
    /// Nudge filled the composer with mentions (event, with how many).
    public static let messagesCountdownNudge: StaticString = "messages.countdown.nudge"
    /// A reminder was armed, moved or removed (event, with which).
    public static let messagesCountdownReminder: StaticString = "messages.countdown.reminder"
    /// A Live Activity started (event, local or push).
    public static let messagesCountdownActivityStart: StaticString = "messages.countdown.activityStart"
    /// A Live Activity ended (event, with why).
    public static let messagesCountdownActivityEnd: StaticString = "messages.countdown.activityEnd"
    /// One second's tick of the visible countdowns: the main thread's whole cost of counting
    /// (interval, with how many rows it touched).
    public static let messagesCountdownTick: StaticString = "messages.countdown.tick"
    /// A bubble reached zero on screen: the ring closed and "Now" took the time's place (event).
    public static let messagesCountdownZero: StaticString = "messages.countdown.zero"
}
