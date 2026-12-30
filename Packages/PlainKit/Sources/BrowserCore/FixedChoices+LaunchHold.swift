import Foundation

public extension FixedChoices {
    /// A restored tab whose load has not begun this long after the saved session came back is
    /// started by the launch hold itself, instead of the picture giving way to a page that was
    /// never asked for. The restore normally starts it within a frame.
    static let launchHoldStartAfter: TimeInterval = 2
    /// A load that does not begin this long, even when the hold asked for it (or a saved session
    /// that does not come back), gives way to the tab's error state with Reload. A running load has
    /// no limit here: it ends by its paint, its failure, Stop or a navigation.
    static let launchHoldNeverStarted: TimeInterval = 10
    /// The picture lets go this long after a load ended without the paint probe seeing it paint.
    /// The probe can miss a page that has drawn (an address WebKit writes differently from
    /// Foundation, a frame the hidden page never gets), and the picture would then hold for good,
    /// taking every touch.
    static let launchHoldAfterLoad: TimeInterval = 1.5
}
