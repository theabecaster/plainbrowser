import Foundation

public extension FixedChoices {
    /// A restored tab whose load has not begun this long after the saved session came back (its
    /// web view not live, nothing loading) is started by the launch hold itself, instead of the
    /// picture giving way to a page that was never asked for (fix-relaunch-white, 2026-12-16).
    /// The restore normally starts it within a frame; two seconds is far past that and still
    /// inside the time a person reads the picture as the page.
    static let launchHoldStartAfter: TimeInterval = 2
    /// What has no end of its own: a load that does not begin even when the hold asked for it
    /// (or a saved session that does not come back) this long. The picture then gives way to the
    /// tab's error state with Reload. A running load has no limit here: it ends by its paint, its
    /// failure (WebKit's own timeout brings the error page), Stop or a navigation; cutting a slow
    /// page off would be worse than waiting for it (design lead, 2026-12-16). Ten seconds: a start
    /// is a matter of frames, so anything this late will not come by itself.
    static let launchHoldNeverStarted: TimeInterval = 10
    /// A load that ended this long ago without the paint probe seeing it paint: the page is what
    /// there is, and the picture lets it go. The probe can miss a page that has drawn (an address
    /// WebKit writes differently from Foundation, a frame the hidden page never gets); the
    /// picture then held, taking every touch, for good: the owner's page froze after a return
    /// (b97 to b99, 2026-12-17). One and a half seconds: the probe answers within a few frames of
    /// the load's end, so a page it has not seen by then it will not see.
    static let launchHoldAfterLoad: TimeInterval = 1.5
}
