import Foundation

/// Comment mentions (docs/research/comment-mentions-design.md §5, "Signposts"). The field's
/// signposts (`suggest`, `pick`, `leaveOutPage`) and the tap's (`open`) are the UI's; the engine's are the
/// deliveries, the removal and the take-back.
extension Signposts {
    /// The strip above the comment field: from the keystroke that opened it to its first frame
    /// at rest (interval, with how many friends show).
    public static let commentsMentionSuggest: StaticString = "comments.mention.suggest"
    /// A friend picked from the strip (event: "tap" or "key").
    public static let commentsMentionPick: StaticString = "comments.mention.pick"
    /// The post's answer, until every card it authorizes is in the outbox (interval; message:
    /// the count).
    public static let commentsMentionSend: StaticString = "comments.mention.send"
    /// A mention row or card tapped, until the comment is on screen (interval; message
    /// `notification` or `card`, and `found`, `gone`, `off` or `chat`).
    public static let commentsMentionOpen: StaticString = "comments.mention.open"
    /// Leave Out Page: the page capsule's `xmark` took the page out of this draft (event).
    public static let commentsMentionLeaveOutPage: StaticString = "comments.mention.leaveOutPage"
    /// Remove My Name: the menu tap until the server's answer (interval).
    public static let commentsMentionRemove: StaticString = "comments.mention.remove"
    /// Your Name in Comments (Passport, design §1.4a): the list opened, until its first rows
    /// (interval).
    public static let commentsNamesList: StaticString = "comments.names.list"
    /// Your Name in Comments: the next page (its last rows on screen, or Try Again) until its
    /// answer, failures included (interval).
    public static let commentsNamesPage: StaticString = "comments.names.page"
    /// A Delete within the window, from its answer until every unsend is queued (interval;
    /// message: the count).
    public static let commentsMentionUnsend: StaticString = "comments.mention.unsend"
}
