// Frameless mode (docs/research/frameless-plan.md): the values Plain decides, each with its reason.
extension FixedChoices {
    /// The icon's side, in points: the size of the bar's own round buttons, so it reads as one of
    /// them, and above the 44 pt a finger needs.
    public static let framelessButtonSize: Double = 48
    /// The page has rested this long, in seconds, before the icon comes: the gaps between quick flicks are
    /// shorter, and it belongs to a pause, not to the scroll.
    public static let framelessButtonRest: Double = 0.6
    /// How long the icon stands from when it can be seen, in seconds: time to notice it, know it and reach it.
    /// It leaves by itself, since people dislike a button that floats over what they read
    /// (docs/research/frameless-voices.md), and More has the same.
    public static let framelessButtonStay: Double = 4
    /// The same with its words, which want reading first.
    public static let framelessWordsStay: Double = 6
    /// The words take no more than this much of the page's width: more would cover a line of what is read.
    /// Spanish fits on the narrowest iPhone, 53 % of it.
    public static let framelessWordsShare: Double = 0.6
    /// A scroll this far takes the icon away, in points: a slipping tap stays below it.
    public static let framelessButtonScroll: Double = 10
    /// Gone sooner than this, in seconds, it could not be read, and the page's next pause has it again.
    public static let framelessButtonReadable: Double = 2
    /// So often on one page at most: someone who never rests there does not want it now.
    public static let framelessButtonShowings = 3
    /// The page says within this long, in seconds, what it holds in place at the bottom: later the reader may have
    /// moved on, and the icon comes at its usual place.
    public static let framelessPlaceWait: Double = 0.1
    /// What is held in place over this much of the screen's height is the page itself or a column of it, not a bar
    /// at its bottom.
    public static let framelessPageShare: Double = 0.8
    /// Passed over this many times in a row, the icon comes once on a site and no longer on each page: once can
    /// be missed and twice chance, three in a row is an answer.
    public static let framelessIgnoredLimit = 3
    /// And never again by itself after this many.
    public static let framelessIgnoredLimitForGood = 10
    /// The address pushed this far off its own edge goes frameless when it is let go, in points from where
    /// the finger landed: past a slipping tap (about 10 pt), and the smallest phone has 32 under the address.
    public static let framelessPushDistance: Double = 24
    /// The small pill and the slim band stand nearer the edge: there this share of the room between the finger and
    /// the edge is enough, where that is less, so a push that begins low on the pill can still end on the screen.
    public static let framelessPushRoomShare: Double = 0.7
    /// But never less than this, in points: a slipping tap moves about 10.
    public static let framelessPushLeast: Double = 12
    /// Or let go this fast that way, in points per second; the same speed back cancels. The bar's other
    /// flick, the switcher's.
    public static let framelessPushFlick = galleryFlickSpeed
    /// The icon stays off a page's last screen, but for pages shorter than this many screens: there
    /// the first scroll already lands on it (Hacker News, 2026-12-25), and the icon would never come.
    public static let framelessShortPage: Double = 3
    /// The strip along the bottom edge whose tap brings the bars back, in points, on every screen:
    /// Apple's smallest target, since it is the one way back that is always there. The page's bottom
    /// inset matches it, so no footer of the page sits under it.
    public static let framelessEdgeHeight: Double = 44
    /// How much further than its own height a top bar goes off the screen, in points: the glass's soft
    /// shadow reaches about 27 pt below it, and hung over the page's first lines on the Duo's inner
    /// screen with the bar's bottom just off the edge.
    public static let framelessBandClearance: Double = 32
    /// The tap that brings the bars back is lifted within this many seconds and points: a finger that
    /// stays longer or moves further is scrolling, selecting or swiping home.
    public static let framelessEdgeTapTime: Double = 0.35
    public static let framelessEdgeTapReach: Double = 10
    /// A second tap on the strip within this many seconds of the one that brought the bars back belongs
    /// to it: on a phone with a Home button the address pill comes up under that finger. Later ones are the bar's.
    public static let framelessEdgeSecondTap: Double = 0.3
    /// Back on the closed Duo, the clock fades in this much later, in seconds: its place is known once the
    /// column is there, and asked for sooner it flies over the page from where a window without one has it.
    public static let framelessClockWait: Double = 0.1
    /// The closed Duo's page shows its new lines after this long at most, in seconds, also where the page
    /// is too busy to say that they are at their place: longer reads as a page that hangs.
    public static let framelessPageWait: Double = 0.4
    /// Back on a Duo's outer screen that Plain never saw with its bars, the system says that it has a column only
    /// during the way back. The page keeps its lines for a new width that comes within this long, in seconds:
    /// the way back and as much again.
    public static let framelessColumnWait: Double = 1
    /// How long the hint stays at least, in seconds, before the next scroll may take it: time to
    /// read seven words twice.
    public static let framelessHintMinimum: Double = 4
    /// The hint counts as read after this long on screen, in seconds: seven words once, at an unhurried
    /// pace. Someone who comes back sooner sees it again next time.
    public static let framelessHintRead: Double = 2
    /// After a field, a question or the reader the page must be this quiet, in seconds, before it is alone
    /// again: moving on to the next field or a page that starts to load comes well inside it.
    public static let framelessReturnWait: Double = 0.4
    /// It waits this long for that, in seconds, and then leaves the bars: later, their going would no longer
    /// read as the end of what brought them.
    public static let framelessReturnLimit: Double = 10
    /// The bars come and go for a page this often within this many seconds, and then stay: a page that
    /// takes and leaves the keys by itself must not make them flicker.
    public static let framelessPauseLimit = 3
    /// A page that was under a sheet, or got a new size, says within this long whether a field has the keys, in seconds; one that
    /// does not keeps the bars. A page at rest answers in a few milliseconds.
    public static let framelessFieldWait: Double = 1
    public static let framelessPauseWindow: Double = 30
}
