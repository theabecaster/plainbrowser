// Frameless mode (docs/research/frameless-plan.md): the values Plain decides, each with its reason.
extension FixedChoices {
    /// A page that has drawn nothing yet is asked again after this long, in seconds: it answers at once as long as
    /// the next document is not there, and a tenth is not seen.
    public static let framelessPaintWait: Double = 0.1
    /// The address pushed this far off its own edge goes frameless when it is let go, in points from where
    /// the finger landed: past a slipping tap (about 10 pt), and the smallest phone has 32 under the address.
    public static let framelessPushDistance: Double = 24
    /// The small pill and the slim band stand nearer the edge: there this share of the room between the finger and
    /// the edge is enough, where that is less, so a push that begins low on the pill can still end on the screen.
    public static let framelessPushRoomShare: Double = 0.7
    /// But never less than this, in points: a slipping tap moves about 10.
    public static let framelessPushLeast: Double = 12
    /// The paper is made once nobody has touched the window for this long, in seconds: after a lift, and before
    /// the next thing done.
    public static let framelessPaperRest: Double = 0.5
    /// The moment is looked for this often, in seconds, and so many times: 20 s. After that whatever ends (a load,
    /// a scroll, a field's focus) asks again, and nothing wakes up for a page that never comes to rest.
    public static let framelessPaperLook: Double = 0.25
    public static let framelessPaperLooks = 80
    /// Memory was short: the paper is made again after this long at the earliest, in seconds, when whatever needed
    /// the memory has had it.
    public static let framelessPaperAfterWarning: Double = 5
    /// Or let go this fast that way, in points per second; the same speed back cancels. The bar's other
    /// flick, the switcher's.
    public static let framelessPushFlick = galleryFlickSpeed
    /// The lesson of the push comes this often in all, and once in a launch: once can be missed, more than three
    /// times is a nag. As the taught swipe up.
    public static let framelessTipShows = 3
    /// So often in one launch at most, where it was gone before it could be read.
    public static let framelessTipTries = 3
    /// It comes once the bar and the page have been still this long, in seconds: after the glance a new page gets.
    public static let framelessTipRest: Double = 1
    /// How long it stays, in seconds: both dips and time to read eight words twice.
    public static let framelessTipStay: Double = 5
    /// Up this long, in seconds, it could be read, and counts.
    public static let framelessTipRead: Double = 2
    /// The page scrolls by more than this many screens: a shorter one gains nothing from being alone.
    public static let framelessTipPage: Double = 0.5
    /// The screen is looked at this often, in seconds, while the lesson waits or stands: a quarter of its rest.
    public static let framelessTipLook: Double = 0.25
    /// How far the address dips, in points: half the push, so the way is plain and nothing is hidden.
    public static let framelessDip: Double = framelessPushDistance / 2
    /// The dip begins this long after the words, in seconds: they are there to say what it means.
    public static let framelessDipDelay: Double = 0.35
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
    /// After this long without a quiet page, in seconds, it is looked at only every so often: a page that moves
    /// all the time, or a load that hangs. The bars still go once it is quiet: only the person ends frameless.
    public static let framelessReturnPatience: Double = 10
    public static let framelessReturnSlowLook: Double = 2
    /// The bars come for a field of one page this often within this many seconds, and then stay until that time is
    /// over: a page that takes and leaves the keys by itself must not make them flicker.
    public static let framelessPauseLimit = 3
    public static let framelessPauseWindow: Double = 30
    /// A page that was under a sheet, or got a new size, says within this long whether a field has the keys, in seconds; of one that
    /// does not, what it said last holds. A page at rest answers in a few milliseconds.
    public static let framelessFieldWait: Double = 1
    /// A focus this soon after a finger came down on the page is that finger's, in seconds: a tap and what a slow page
    /// makes of it. Any other the page took by itself.
    public static let framelessFieldTouch: Double = 1
    /// A keyboard is one from this height on, in points: a keyboard on a desk leaves a bar of shortcuts of about 70
    /// on screen, and the lowest real one, on a phone on its side, takes about 160.
    public static let framelessKeyboardLeast: Double = 120
    /// The tab a page opens is empty for a moment before its load begins. After this long, in seconds, it is a page
    /// that shows nothing, and the bars come.
    public static let framelessNewTabWait: Double = 1
}
