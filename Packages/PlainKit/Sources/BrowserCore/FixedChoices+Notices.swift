import Foundation

// Moderation notices and appeals (docs/research/mod-notices-design.md §7, docs/messages-api.md
// §12b). Every number is the server's; the app only mirrors it, so a person is never told
// something the server would refuse.
extension FixedChoices {
    /// An appeal says, after trimming, at least 10 characters: enough for "Not spam, my own site".
    /// The server refuses fewer (`400 bad_request`); the send arrow stays off below it.
    public static let moderationAppealMinCharacters = 10
    /// At most 1,000 characters (Unicode scalars, after the server's cleaning): long enough to
    /// make a case, short enough for one person to read whole.
    public static let moderationAppealMaxCharacters = 1000
    /// And at most 4,000 UTF-8 bytes, the server's second bound.
    public static let moderationAppealMaxBytes = 4000
    /// The counter shows only in the last 100 characters: a number nobody needs earlier is noise
    /// (owner, 2026-12-04: every string earns its place).
    public static let moderationAppealCounterFrom = 900
    /// Inside the app (the Passport and Notices opening) the list is read again at most this
    /// often: each read costs one of the account's 120 an hour, and a decision is never
    /// minutes-urgent. Each activation reads once whatever this says (design §7).
    public static let noticesRefreshInterval: TimeInterval = 30
    /// The acknowledgment names at most 50 entries a call (the server's bound).
    public static let noticesSeenBatch = 50
    /// An acknowledgment can answer a newer revision of the same entry, which is acknowledged in
    /// turn; this many rounds at most, so a server that keeps moving never holds the screen.
    public static let noticesSeenRounds = 3
    /// The open's toast looks this many pages deep for an unseen entry that deserves one: the
    /// server lists waiting appeals and every unseen entry first, 50 a page, so fifty quiet ones
    /// (holds, report outcomes) could push a removal to the second page and keep it from ever
    /// being told. Three pages is a read or two more only for such an account. A toast kept for a
    /// later open is looked for as deep before the entry's own answer decides.
    public static let noticesToastPages = 3
    /// A limit's wait (429) is taken from the server only up to a day, its longest limit; a
    /// missing, broken or larger value waits a minute or a day, never a wait the app cannot
    /// count.
    public static let noticesLimitWaitMax: TimeInterval = 86_400
    /// The person's own comment shows this many lines on an entry; a tap shows it whole.
    public static let noticesTextLines = 6
}
