import Foundation

/// What group mentions decide.
extension FixedChoices {
    /// Rows the suggestions show before they scroll; small screens and the accessibility sizes show
    /// fewer (`messagesMentionListShare`).
    public static let messagesMentionRows = 4
    /// The most of the conversation's height (between its header and the keyboard) the
    /// suggestions take: the message being answered stays in view.
    public static let messagesMentionListShare = 0.4
    /// Characters typed after `@` before the suggestions stop looking: longer than any name a
    /// person types to find someone, short of a sentence.
    public static let messagesMentionQueryMax = 32
    /// A suggestion's avatar, in points (a sender's avatar in a group is 28 too).
    public static let messagesMentionAvatar = 28.0
    /// No switch for mentions in muted chats: a muted group still alerts for a mention of you,
    /// within the server's per-sender caps (3 a minute, 10 an hour).
    public static let messagesMentionsBreakGroupMute = true
    /// `@` only, never a bare name, opens the suggestions.
    public static let messagesMentionTrigger: Character = "@"
}
