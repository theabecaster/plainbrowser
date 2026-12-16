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
}
