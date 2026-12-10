import Foundation

/// What group mentions decide (docs/research/group-mentions-design.md; lane `group-mentions`).
extension FixedChoices {
    /// Rows the suggestions show before they scroll: four people read at a glance and leave the
    /// conversation visible above them on a 17; the SE, the Duo's outer screen and the
    /// accessibility sizes show fewer (`messagesMentionListShare`).
    public static let messagesMentionRows = 4
    /// The most of the conversation's height (between its header and the keyboard) the
    /// suggestions take: the message being answered stays in view.
    public static let messagesMentionListShare = 0.4
    /// Characters typed after `@` before the suggestions stop looking: longer than any name a
    /// person types to find someone, short of a sentence.
    public static let messagesMentionQueryMax = 32
    /// A suggestion's avatar, in points (a sender's avatar in a group is 28 too).
    public static let messagesMentionAvatar = 28.0
    /// The wash behind a mention of the user in someone else's bubble: the accent at this
    /// opacity in light and in dark, enough to find it while scrolling, never a highlighter.
    public static let messagesMentionWashLight = 0.16
    public static let messagesMentionWashDark = 0.26
    /// No switch for mentions in muted chats (owner decision D1 open; recommended none): a
    /// muted group still alerts for a mention of you, as WhatsApp and Telegram do, within the
    /// server's per-sender caps (3 a minute, 10 an hour).
    public static let messagesMentionsBreakGroupMute = true
    /// `@` only, never a bare name, opens the suggestions (design §3.1).
    public static let messagesMentionTrigger: Character = "@"
}
