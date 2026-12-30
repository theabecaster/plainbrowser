import Foundation

// Pop-ups a page opens without a tap (docs/decisions.md, "Pop-ups: held back without a tap, said
// once, allowed per site").
extension FixedChoices {
    /// A page opens a window only from the user's own tap: a sign-in or a payment that needs a
    /// window starts from one. A site that needs more gets Pop-ups in its Site Settings, remembered
    /// for it.
    public static let popupsNeedATap = true
    /// A site the user allowed opens at most this many windows by itself per page load; more on one
    /// page is a site spawning tabs, which no allow should buy. Past it they are held back and the
    /// notice says so.
    public static let popupsOpenedPerPage = 3
    /// Pop-ups one tab's pages open by themselves on allowed sites, across its page loads: a page
    /// that reloads itself to start its count again stops here.
    public static let popupsOpenedPerTab = 10
    /// After the notice went, a pop-up held back this soon after a tap on the page is said again:
    /// the user may be waiting for what their tap asked for. Later, or with no tap, it is counted
    /// silently, so a page that tries on a timer never nags.
    public static let popupRetellAfterTap = Duration.seconds(5)
    /// Held-back pop-ups one page load counts at most; past this its tries are dropped unread, so a
    /// page that tries in a loop costs nothing.
    public static let popupsCountedPerPage = 100
    /// The longest address a held-back pop-up may have; a longer one is dropped, since the notice
    /// keeps it in memory until the page goes.
    public static let popupMaxURLLength = 8_192
}
