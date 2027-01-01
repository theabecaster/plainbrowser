import Foundation

// Moderation notices and appeals (docs/messages-api.md §12b). The limits are the server's; the app
// mirrors them, so a person is never told something the server would refuse.
extension FixedChoices {
    /// An appeal's least characters after trimming: the server refuses fewer (`400 bad_request`),
    /// so the send arrow stays off below it.
    public static let moderationAppealMinCharacters = 10
    /// At most this many characters (Unicode scalars, after the server's cleaning).
    public static let moderationAppealMaxCharacters = 1000
    /// And at most 4,000 UTF-8 bytes, the server's second bound.
    public static let moderationAppealMaxBytes = 4000
    /// The counter shows only in the last 100 characters.
    public static let moderationAppealCounterFrom = 900
    /// Past the limit by this many characters the counter stops counting, so a huge paste is not
    /// cleaned on every keystroke.
    public static let moderationAppealCounterOverLimit = 100
    /// Inside the app the list is read again at most this often: each read costs one of the
    /// account's 120 an hour. Each activation reads once whatever this says.
    public static let noticesRefreshInterval: TimeInterval = 30
    /// The acknowledgment names at most 50 entries a call (the server's bound), and a page holds
    /// at most as many: a page with more is not used.
    public static let noticesSeenBatch = 50
    /// A Notices answer is refused past this many bytes, as it arrives: the activation's read runs
    /// unasked, so a broken answer must never take the memory. A full page is about 1 MB at most.
    public static let noticesAnswerBytes = 2 << 20
    /// A comment's words show at most this many characters (Unicode scalars), the server's own
    /// bound on a comment.
    public static let noticesTextScalars = 500
    /// A moderator's note to an appeal, at most this many (the server's bound).
    public static let noticesNoteScalars = 280
    /// An entry's id is at most this many characters. The server's are UUIDs (36); this leaves the
    /// app free of one id format.
    public static let noticesIDMaxLength = 64
    /// An acknowledgment can answer a newer revision of the same entry, which is acknowledged in
    /// turn; this many rounds at most, so a server that keeps moving never holds the screen.
    public static let noticesSeenRounds = 3
    /// The open's toast reads on until every unseen entry is read, this many pages at most: the
    /// server lists unseen entries first, 50 a page, and a removal can sit past any few pages. Read
    /// only while unseen ones remain, since each page is one of the account's 120 reads an hour.
    public static let noticesToastPages = 20
    /// A row on screen the list no longer places is looked for this many pages deep, then read on
    /// its own: a server that answers each page with nothing new never spends the account's reads.
    public static let noticesPlacePages = 5
    /// The list's end stops at Try Again after this many pages in a row that placed nothing new;
    /// otherwise a server whose pages are empty under a new cursor each time would spend the 120
    /// reads an hour that appeals need too.
    public static let noticesBarrenPages = 3
    /// A limit's wait (429) is taken from the server only up to a day, its longest limit; a missing
    /// or broken value waits a minute.
    public static let noticesLimitWaitMax: TimeInterval = 86_400
    /// The person's own comment shows this many lines on an entry; a tap shows it whole.
    public static let noticesTextLines = 6
    /// An appeal draft is kept across a quit up to this many characters, so a huge paste, which
    /// cannot be sent anyway, is never written whole.
    public static let noticesDraftKeptCharacters = 10_000
    /// Appeal drafts are written this long after the last keystroke. Backgrounding, sending,
    /// clearing and signing out write at once.
    public static let noticesDraftSaveDelay = Duration.milliseconds(500)
    /// Even without a pause in typing, changed appeal drafts are written at least this often.
    public static let noticesDraftSaveMaxInterval = Duration.seconds(2)
}
