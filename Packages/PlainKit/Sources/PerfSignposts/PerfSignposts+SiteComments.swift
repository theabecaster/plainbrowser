/// Site Comments' signposts (docs/research/site-comments.md, "Signposts").
extension Signposts {
    /// Interval: the page sheet's row tapped, until the first rows, the empty state, a failure or
    /// an off state is on screen. `commentsSheet` is its first part, without the network.
    public static let commentsOpen: StaticString = "comments.open"
    /// Interval: the row tapped, until the sheet's first frame (budget `commentsSheetMs`).
    public static let commentsSheet: StaticString = "comments.sheet"
    /// Interval: a later page of top-level comments, from the last row showing to its rows.
    public static let commentsPage: StaticString = "comments.page"
    /// Interval: a sub-thread's replies, from the tap to its rows.
    public static let commentsReplies: StaticString = "comments.replies"
    /// Interval: Post tapped, until the server answers.
    public static let commentsPost: StaticString = "comments.post"
    /// Interval: the heart tapped, until the server answers.
    public static let commentsLike: StaticString = "comments.like"
    /// Interval: the friends lookup (matching the index and the `get`).
    public static let commentsFriends: StaticString = "comments.friends"
    /// Event: a link in a comment was tapped (the new tab's load has its own intervals).
    public static let commentsLink: StaticString = "comments.link"
    /// Interval: a commenter's username tapped, until their card's first frame (or, for one's
    /// own, the sign-in and the setup, until the Passport is asked for). Its message names where
    /// the tap went: `card`, `own`, `signIn`, `setup`.
    public static let commentsPerson: StaticString = "comments.person"
    /// Interval: the commenter's card's button (Add, Message, Accept, Unblock), until it answers.
    public static let commentsPersonAction: StaticString = "comments.person.action"
}
