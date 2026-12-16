import Foundation

/// What group mentions decide (docs/research/group-mentions-design.md; lane `group-mentions`).
extension FixedChoices {
    /// Rows the suggestions show before they scroll: four people read at a glance and leave the
    /// conversation visible above them on a 17; the SE, the Duo's outer screen and the
    /// accessibility sizes show fewer (`messagesMentionListShare`).
    public static let messagesMentionRows = 4
    /// Rows the suggestions build at a time; more come as the list scrolls near its end or the
    /// keyboard's arrows reach them. Every person stays reachable, but `@` with hundreds of
    /// friends builds a screenful and a little more on the main thread, not a row for each.
    public static let messagesMentionRowsBuilt = 24
    /// The most of the conversation's height (between its header and the keyboard) the
    /// suggestions take: the message being answered stays in view.
    public static let messagesMentionListShare = 0.4
    /// Characters typed after `@` before the suggestions stop looking: longer than any name a
    /// person types to find someone, short of a sentence.
    public static let messagesMentionQueryMax = 32
    /// A suggestion's avatar, in points (a sender's avatar in a group is 28 too).
    public static let messagesMentionAvatar = 28.0
    /// No switch for mentions in muted chats (owner decision D1 open; recommended none): a
    /// muted group still alerts for a mention of you, as WhatsApp and Telegram do, within the
    /// server's per-sender caps (3 a minute, 10 an hour).
    public static let messagesMentionsBreakGroupMute = true
    /// `@` only, never a bare name, opens the suggestions (design §3.1).
    public static let messagesMentionTrigger: Character = "@"
}
