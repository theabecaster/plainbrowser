import Foundation

/// What the Messages interface decides (lane `msg-ui`). Sizes are points.
extension FixedChoices {
    /// A bubble takes at most this share of the conversation's width: lines stay a comfortable
    /// length and the side a message is on reads at a glance (iMessage and Signal sit near 75%).
    public static let messagesBubbleWidthShare = 0.76
    /// A bubble never grows wider than this on a wide screen: a line of text past about 60
    /// characters is hard to read.
    public static let messagesBubbleMaxWidth = 420.0
    /// A card's width on wide screens: a post reads at the size it has in a phone's conversation.
    public static let messagesCardMaxWidth = 300.0
    /// A card's picture is never taller than this: a tall video narrows its card instead, so one
    /// post does not take the whole conversation and what was said about it stays on screen.
    public static let messagesCardPictureMaxHeight = 340.0
    /// The conversation's column on a wide screen: messages and the composer share its edges,
    /// centered, so neither side's messages sit a screen away from the other's.
    public static let messagesColumnMaxWidth = 680.0
    /// The bubble's corner. Rounder than Plain's controls (6 to 10 pt), as every messenger's
    /// bubbles are: the shape says "a message", not "a button".
    public static let messagesBubbleRadius = 18.0
    /// Messages from one person less than this apart read as one run: one name, one tail of
    /// space, one time.
    public static let messagesGroupingSeconds = 120.0
    /// Past this long with no message, the next one gets a time line above it, as a day does.
    public static let messagesTimeBreakSeconds = 3600.0
    /// The composer grows to this many lines, then scrolls (placement §3, "a field that grows to
    /// 5 lines").
    public static let messagesComposerMaxLines = 5
    /// The composer shows how many characters are left once this few remain of the 4,000 a
    /// message holds (protocol §9): early enough to trim before Send turns off, late enough that
    /// nobody writing a normal message ever sees a number.
    public static let messagesComposerCountdownFrom = 200
    /// A swipe on a bubble arms Reply after this travel; it follows the finger at half speed past it.
    public static let messagesReplySwipeArm = 56.0
    /// How far the conversation slides to show its times.
    public static let messagesTimestampReveal = 64.0
    /// Jump to Latest shows once the newest message is further below than this.
    public static let messagesJumpThreshold = 320.0
    /// A draft is written this long after the last keystroke, not on every one.
    public static let messagesDraftSaveDelay: Duration = .milliseconds(400)
    /// A link must sit unchanged in the composer this long before its card is built: no fetch
    /// for half-typed addresses.
    public static let messagesLinkSettle: Duration = .milliseconds(350)
    /// The quick reactions in a message's menu (`messages.md` §5: "six quick ones").
    public static let messagesQuickReactions = ["❤️", "👍", "👎", "😂", "‼️", "❓"]
    /// How many conversations may be pinned (`messages.md` §5).
    public static let messagesMaxPinned = 9
    /// How many messages are measured in one go off the main thread (`messages.md` §8: "windows
    /// of about 200 messages").
    public static let messagesMeasureWindow = 200
    /// A tap on a quote of a message older than what is loaded reads back this many pages
    /// (`MessagesThread.pageSize` each, about 600 messages) looking for it before it says the
    /// original is not available: weeks of a busy chat, without reading a whole history.
    public static let messagesQuoteSearchPages = 10
    /// Review under "Not delivered to Leo" reads back this many pages (about 6,000 messages) for
    /// the key change row that holds the message (review N6). Unlike a quote, the row must be
    /// found, or Accept is nowhere on screen. Further back than this (months of a busy chat
    /// without an Accept), one line says to scroll up for it.
    public static let messagesKeyChangeSearchPages = 100
    /// Older messages are asked for when the top of the history is this close.
    public static let messagesLoadEarlierDistance = 800.0
    /// Decoded card pictures kept in memory, in bytes: about a screen and a half of cards at 3x.
    /// The rest decode again when scrolled back to (off the main thread).
    public static let messagesPictureCacheBytes = 48 * 1024 * 1024
    /// Decoded avatars kept in memory: a long list's rows and a few headers (about 8 MB at
    /// row size). The rest decode again when they show (off the main thread).
    public static let messagesAvatarCacheCount = 120
    /// Send in Plain says "Sent" once its messages have left; this long without that (no
    /// network), it says "Waiting to send" instead. A send online takes well under a second.
    public static let messagesSendConfirmWait: Duration = .seconds(4)
    /// After Retry, how long "Sending…" shows at the least before a message still "Not sent" is
    /// shown as failed again ("Couldn't send · Try Again"). A refusal on the phone comes back
    /// within milliseconds; this keeps "Sending…" readable, never a flicker, and never leaves the
    /// tap without an answer (owner 2026-12-07). A send that goes shows Sent at once.
    public static let messagesRetrySettle: Double = 1.2
    /// The page sheet's Send row shows this many recent people (placement, "up to four").
    public static let messagesSendRowPeople = 4
    /// A key change row's card ("Ana's identity changed." with Accept) on a wide screen: about a
    /// phone's width, so its two lines and buttons stay together in the middle of the column.
    public static let messagesKeyChangeMaxWidth = 360.0
    /// Info opens at full height in a window shorter than this, in points: half of a short window
    /// (the iPhone SE, the Duo's two screens) held only the avatar, with the group's name and its
    /// members under the fold (final batch, 2026-12-06). Taller windows open it at half height,
    /// where the name and the first rows show, and it can be pulled up.
    public static let messagesInfoTallBelowHeight = 800.0
}
