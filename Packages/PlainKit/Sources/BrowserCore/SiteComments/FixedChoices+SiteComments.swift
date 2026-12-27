import Foundation

/// The values Plain decides for Site Comments (docs/research/site-comments.md).
extension FixedChoices {
    /// A comment's longest text, in Unicode scalars: room for a thought, not an article. The
    /// server refuses more.
    public static let commentBodyLimit = 500
    /// The counter shows from here: the last 50 characters, when the limit starts to matter.
    public static let commentCounterFrom = 450
    /// A report's note, as a Messages report's.
    public static let commentNoteLimit = 280
    /// Top-level comments a page, and replies a page: the server's sizes. A screen or two each.
    public static let commentsPageSize = 30
    public static let commentRepliesPageSize = 20
    /// Nothing shows for this long while a thread loads: a fast answer never flashes a spinner.
    public static let commentsLoadingDelay = Duration.milliseconds(500)
    /// A read gives up after this long: the sheet then says it couldn't load, with Try Again.
    public static let commentsReadTimeout: TimeInterval = 15
    /// The account's liked comments are fetched again at most this often when Plain comes to the
    /// front (and at every sign-in): hearts follow the account to a new phone within the hour
    /// without a call on every switch back to the app.
    public static let commentsLikesRefresh: TimeInterval = 3600
    /// The launch's fetch waits this long, so it never competes with the first page load.
    public static let commentsLikesLaunchDelay = Duration.seconds(5)
    /// Likes lift a comment by 6 hours per doubling, at most 2 days: a much-liked comment stays
    /// near the top for a while, and a few accounts' likes cannot pin anything.
    public static let commentLikeRankStep: TimeInterval = 6 * 3600
    public static let commentLikeRankCap: TimeInterval = 48 * 3600
    /// A friend's comment reads as if it were a day newer: it rises, it is not pinned.
    public static let commentFriendRankShift: TimeInterval = 24 * 3600
    /// The first page's index of older comments holds at most this many, and the friends lookup
    /// always asks for this many comments of distinct authors, so the request says nothing.
    public static let commentIndexLimit = 1_000
    public static let commentFriendsLookup = 8
    /// The field grows to this many lines, or this share of the sheet, whichever is less.
    public static let commentComposerLines = 5
    public static let commentComposerShare = 0.25
    /// A link shows as its host and this much of its path.
    public static let commentLinkPathLength = 24
    /// Two links to one site are told apart for VoiceOver by their path's last part, read as
    /// words, up to this many: enough to name an article, short enough to hear in passing.
    public static let commentLinkSpokenWords = 6
    /// A comment opened from a card keeps the accent on its ground for this long, at this strength.
    public static let commentSharedTintHold = Duration.seconds(1)
    public static let commentSharedTintOpacity = 0.12
    /// A card's comment whose Delete was refused after the sheet said it was gone is read again
    /// until a read answers: first after this wait, then twice as long each time up to the cap, so
    /// an offline phone asks rarely and a short outage still ends with the comment back.
    public static let commentRestoreRetryFirst = Duration.seconds(2)
    public static let commentRestoreRetryCap = Duration.seconds(60)
    /// Your Name in Comments shows the system spinner only once its first page has taken this
    /// long: a quick answer never flashes a spinner.
    public static let commentNamesSpinnerDelay = Duration.milliseconds(300)
    /// A pending comment's opacity until the server answers.
    public static let commentPendingOpacity = 0.6
    /// The text column's widest, as the summary's: a line a reader's eye can follow on an iPad.
    public static let commentReadingWidth = 680.0
    /// A sub-thread's indent (`Spacing.l`).
    public static let commentReplyIndent = 16.0
    /// Under this window height the sheet opens large: at medium the thread would be a few lines
    /// (the SE, the Duo's outer screen).
    public static let commentsShortWindow = 700.0

    // Site claims (docs/research/site-claim-design.md).
    /// The claim screen's first look at a new record. DNS services remember "no such record" for
    /// minutes, so a look before the record can exist only makes it show later: nobody has added
    /// one two minutes after they first saw its value. Coming back to Plain after Copy or Send
    /// looks at once.
    public static let siteClaimFirstLook = Duration.seconds(120)
    /// Then a look this often while the screen is open: the server's own shortest gap, so the
    /// record is seen within half a minute of being there.
    public static let siteClaimLookGap = Duration.seconds(30)
    /// After this many looks the gap grows: someone who leaves the screen open for an hour keeps
    /// inside the server's 20 looks an hour.
    public static let siteClaimQuickLooks = 10
    public static let siteClaimSlowLookGap = Duration.seconds(360)
    /// "Waiting for the record." becomes "Still waiting." after this long: most records show
    /// within minutes, so an hour says something may be wrong.
    public static let siteClaimStillWaiting: TimeInterval = 3600
    /// How long the server looks for a new claim's record: its end less this is when it began.
    public static let siteClaimLife: TimeInterval = 7 * 86400
}
