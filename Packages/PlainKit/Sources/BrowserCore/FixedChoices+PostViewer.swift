import Foundation

/// What the post viewer decides (docs/research/post-viewing.md).
extension FixedChoices {
    /// How long a closed viewer's page stays alive, paused: opening the same card again within
    /// it shows the post as it was, with no load. A minute covers "close, read the next message,
    /// look again"; longer would hold a web content process (60 to 150 MB with a video) for a
    /// post the user has left.
    public static let postViewerWarmSeconds: TimeInterval = 60
    /// The finger's travel, as a share of the viewer's height, that takes the closing zoom from
    /// the viewer to the card: half the screen, so the page follows the finger closely.
    public static let postViewerSwipeTravel: Double = 0.5
    /// A swipe down let go past this share of the zoom closes the viewer (the opener swipe's
    /// own share, `openerSwipeCommit`).
    public static let postViewerSwipeCommit: Double = openerSwipeCommit
    /// A flick down faster than this closes it from anywhere; one up as fast keeps it open
    /// (points a second; the opener swipe's `openerSwipeFlickSpeed`).
    public static let postViewerSwipeFlickSpeed: Double = openerSwipeFlickSpeed
    /// The viewer's header: a tap target's height (44 pt) and the margin the media viewer's top
    /// bar has (52 pt there too).
    public static let postViewerHeaderHeight: Double = 52
    /// Nothing is asked of the platform before the tap (no load on touch-down, none when a card
    /// scrolls into view): a card on screen is not a visit, and a speculative load would tell the
    /// platform which posts the user's friends sent. The load starts at the tap and runs under
    /// the 0.3 s zoom, which is where the head start is.
    public static let postViewerLoadsBeforeTap = false
    /// Show Website keeps Post View's picture over the page until the page has this share of its
    /// load: by then WebKit has drawn the page's first screen, so the change is one crossfade from
    /// Plain's view to the page, never a white page or the previous one in between.
    public static let postViewRevealProgress: Double = 0.6
    /// The longest Show Website waits for that before it shows the page as it is: a slow site
    /// shows its own progress rather than a still picture of Post View.
    public static let postViewRevealWait: Duration = .seconds(3)
}
