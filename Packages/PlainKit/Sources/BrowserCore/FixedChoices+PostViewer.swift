import Foundation

/// What the post viewer decides.
extension FixedChoices {
    /// How long a closed viewer's page stays alive, paused, so opening the same card again needs no
    /// load. Longer would hold a web content process (60 to 150 MB with a video) for a post the
    /// user has left.
    public static let postViewerWarmSeconds: TimeInterval = 60
    /// The finger's travel, as a share of the viewer's height, that takes the closing zoom from the
    /// viewer to the card.
    public static let postViewerSwipeTravel: Double = 0.5
    /// A swipe down let go past this share of the zoom closes the viewer.
    public static let postViewerSwipeCommit: Double = openerSwipeCommit
    /// A flick down faster than this (points a second) closes it from anywhere; one up as fast
    /// keeps it open.
    public static let postViewerSwipeFlickSpeed: Double = openerSwipeFlickSpeed
    /// The viewer's header: a 44 pt target and the margin the media viewer's top bar has.
    public static let postViewerHeaderHeight: Double = 52
    /// Nothing is asked of the platform before the tap: a card on screen is not a visit, and a
    /// speculative load would tell the platform which posts the user's friends sent.
    public static let postViewerLoadsBeforeTap = false
    /// Show Website keeps Post View's picture over the page until the page has this share of its
    /// load: by then WebKit has drawn the first screen, so no white page or previous page shows in
    /// between.
    public static let postViewRevealProgress: Double = 0.6
    /// The longest Show Website waits for that before it shows the page as it is.
    public static let postViewRevealWait: Duration = .seconds(3)
}
