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
    /// Once past the limit by this many characters, the counter stops counting further (it still
    /// shows red past the limit, without cleaning an uncapped paste on every keystroke; review
    /// 133-7).
    public static let moderationAppealCounterOverLimit = 100
    /// Inside the app (the Passport and Notices opening) the list is read again at most this
    /// often: each read costs one of the account's 120 an hour, and a decision is never
    /// minutes-urgent. Each activation reads once whatever this says (design §7).
    public static let noticesRefreshInterval: TimeInterval = 30
    /// The acknowledgment names at most 50 entries a call (the server's bound), and a page holds
    /// at most as many: a page with more is not used.
    public static let noticesSeenBatch = 50
    /// A Notices answer is read up to this many bytes and refused past it, as it arrives (review
    /// 121-1): the activation's read runs unasked, so a broken answer must never take the memory.
    /// A full page is far below it: 50 entries, each a comment of at most 2,000 bytes and a note
    /// of at most 1,120, even with every character escaped, is about 1 MB.
    public static let noticesAnswerBytes = 2 << 20
    /// A comment's words show at most this many characters (Unicode scalars), the server's own
    /// bound on a comment: anything longer is not the server's and is clipped there.
    public static let noticesTextScalars = 500
    /// A moderator's note to an appeal, at most this many (the server's bound).
    public static let noticesNoteScalars = 280
    /// An entry's id is at most this many characters: the server's ids are UUIDs (36), so this
    /// only refuses what no server sends, without tying the app to one id format (review 120-2).
    public static let noticesIDMaxLength = 64
    /// An acknowledgment can answer a newer revision of the same entry, which is acknowledged in
    /// turn; this many rounds at most, so a server that keeps moving never holds the screen.
    public static let noticesSeenRounds = 3
    /// The open's toast reads on until every unseen entry is read, this many pages at most: the
    /// server lists waiting appeals and every unseen entry first, 50 a page, and nothing caps how
    /// many are unseen (a frequent reporter's outcomes, a sweep's holds), so a removal can sit
    /// past any fixed few pages and never be told (review 105-3). Twenty pages is a thousand
    /// unseen entries, more than any account gathers in the year retention keeps them; each
    /// page is one of the account's 120 reads an hour, read only while unseen ones remain. A toast
    /// kept for a later open is looked for as deep before the entry's own answer decides.
    public static let noticesToastPages = 20
    /// A row on screen the list no longer places is looked for this many pages deep, then read
    /// on its own: a broken server that answers each page with nothing new under a new cursor
    /// never spends the account's reads (review 113-1). Five pages is 250 entries, past any row
    /// a person scrolled to without the list's end already holding it.
    public static let noticesPlacePages = 5
    /// The list's end stops at Try Again after this many pages in a row that placed nothing new:
    /// a server whose pages are empty under a new cursor each time would otherwise have the end
    /// ask forever, spending the account's 120 reads an hour that appeals need too (review
    /// 117-1). Three is past any real list (each page holds 50 entries, the server's pages are
    /// never empty before the end), and Try Again asks one page each tap.
    public static let noticesBarrenPages = 3
    /// A limit's wait (429) is taken from the server only up to a day, its longest limit; a
    /// missing, broken or larger value waits a minute or a day, never a wait the app cannot
    /// count.
    public static let noticesLimitWaitMax: TimeInterval = 86_400
    /// The person's own comment shows this many lines on an entry; a tap shows it whole.
    public static let noticesTextLines = 6
    /// An appeal draft is kept across a quit up to this many characters, ten times what an
    /// appeal may hold: the words are saved after a pause, and a huge paste (which cannot be
    /// sent before it is cut down) must not make saves write it whole (review 125-3).
    public static let noticesDraftKeptCharacters = 10_000
    /// Appeal drafts are written this long after the last keystroke: a pause in typing is when a
    /// draft is worth keeping, and a kill within half a second of a keystroke loses at most that
    /// keystroke's change. Backgrounding, sending, clearing and signing out write at once.
    public static let noticesDraftSaveDelay = Duration.milliseconds(500)
    /// Even without a pause in typing, dirty appeal drafts are written at least this often:
    /// continuous typing across a crash or kill loses at most two seconds of words (review 135-5).
    public static let noticesDraftSaveMaxInterval = Duration.seconds(2)
}
