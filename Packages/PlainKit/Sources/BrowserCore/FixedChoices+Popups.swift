import Foundation

// Pop-ups a page opens without a tap (docs/decisions.md, "Pop-ups: held back without a tap, said
// once, allowed per site"). In a file of its own so the lanes that edit FixedChoices.swift never
// meet here.
extension FixedChoices {
    /// A page opens a window only from the user's own tap, as in Safari and Chrome: pop-unders and
    /// pages that open tabs on load are the old web's worst nag, and a sign-in or a payment that
    /// needs a window starts from a tap. No setting: a site that needs more gets Pop-ups in its
    /// Site Settings, remembered for it.
    public static let popupsNeedATap = true
    /// A site the user allowed opens at most this many windows by itself per page load: a sign-in
    /// or a payment opens one, a site that opens its links in windows a few; more on one page is a
    /// site spawning tabs, which no allow should buy. Past it they are held back and the notice
    /// says so, as on any other site.
    public static let popupsOpenedPerPage = 3
    /// Pop-ups one tab's pages open by themselves on allowed sites, across its page loads: a page
    /// that reloads itself to start its count again stops here. A pop-up a site opened by itself
    /// never opens one by itself in turn.
    public static let popupsOpenedPerTab = 10
    /// After the notice went, a pop-up held back this soon after a tap on the page is said again:
    /// the user may be waiting for what their tap asked for (a sign-in that opens its window once a
    /// request returns). Later, or with no tap, it is counted silently: a page that tries on a
    /// timer never nags.
    public static let popupRetellAfterTap = Duration.seconds(5)
    /// Held-back pop-ups one page load counts at most. A page that tries in a loop still gets one
    /// notice; past this many its tries are dropped unread, so a runaway page costs nothing.
    public static let popupsCountedPerPage = 100
    /// The longest address a held-back pop-up may have; a longer one is dropped (no real page
    /// opens one, and the notice keeps it in memory until the page goes).
    public static let popupMaxURLLength = 8_192
}
