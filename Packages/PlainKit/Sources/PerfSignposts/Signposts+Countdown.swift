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
    /// A Live Activity card's answer stopped before it was sent (event, with a fixed reason and the
    /// app state; never a key, tag or words: V5).
    public static let messagesCountdownAnswerDropped: StaticString = "messages.countdown.answerDropped"
    /// An answer waiting on its card or in the bubble, from the tap to the answer shown (interval,
    /// ends "taken" or "refused"); "ignored" (event) for a tap while one waits.
    public static let messagesCountdownAnswerPending: StaticString = "messages.countdown.answerPending"
    /// A Live Activity started (event, local or push).
    public static let messagesCountdownActivityStart: StaticString = "messages.countdown.activityStart"
    /// A Live Activity ended (event, with why).
    public static let messagesCountdownActivityEnd: StaticString = "messages.countdown.activityEnd"
    /// One second's tick of the visible countdowns: the main thread's whole cost of counting
    /// (interval, with how many rows it touched).
    public static let messagesCountdownTick: StaticString = "messages.countdown.tick"
    /// A bubble reached zero on screen: the ring closed and "Now" took the time's place (event).
    public static let messagesCountdownZero: StaticString = "messages.countdown.zero"
    /// One serial pass of `CountdownEffectsRunner` (interval, with key count; event on triggers).
    public static let messagesCountdownPass: StaticString = "messages.countdown.pass"
    /// A Can't stop fast path or R5 wait/deadline event (message: core rule tag).
    public static let messagesCountdownStop: StaticString = "messages.countdown.stop"
    /// A lock-free at-once reminder removal (event, message: core rule tag).
    public static let messagesCountdownAtOnce: StaticString = "messages.countdown.atOnce"
    /// A delivered reminder row removed (event, message: core rule tag).
    public static let messagesCountdownRowRemove: StaticString = "messages.countdown.rowRemove"
    /// A Live Activity updated, retimed or redrawn (event, message: core rule tag).
    public static let messagesCountdownActivityUpdate: StaticString = "messages.countdown.activityUpdate"
    /// Sign-out countdown cleanup from `signOutOpen` until clean (interval/event).
    public static let messagesCountdownSignOut: StaticString = "messages.countdown.signOut"
}

extension Signposts {
    /// The on-device model shortening a countdown's message for its Live Activity.
    public static let countdownShortLabelModel: StaticString = "messages.countdown.shortLabel"
}
