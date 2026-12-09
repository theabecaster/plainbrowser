import Foundation

/// The pop-ups one page load tried to open without a tap, and what Plain does with each
/// (docs/decisions.md, "Pop-ups: held back without a tap, said once, allowed per site";
/// docs/state-rules.md, "Toasts" and §4). A tab's engine keeps one per page load: a new document
/// starts a new one.
///
/// - On a site the user allowed, a pop-up from the site itself opens, up to
///   `FixedChoices.popupsOpenedPerPage` per page load.
/// - Otherwise it is held back. The first held back on a page load is told (the notice); after
///   that the notice comes back only once the user has tapped the page again (they may be
///   waiting for something it held back), never by itself.
public struct PagePopups: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        /// Open it now, as the opener's child tab: the site is allowed and under the cap.
        case open
        /// Held back: say so, with how many this page load held back so far.
        case tell(count: Int)
        /// Held back, silently: the notice already went up for this page load.
        case hold(count: Int)
        /// Past `FixedChoices.popupsCountedPerPage`: dropped unread.
        case drop
    }

    /// Pop-ups held back this page load.
    public private(set) var held = 0
    /// Pop-ups an allowed site opened by itself this page load.
    public private(set) var opened = 0
    /// The notice went up for this page load.
    public private(set) var told = false
    /// The last tap on the page after the notice went up.
    private var tapAfterTold: ContinuousClock.Instant?

    public init() {}

    /// A pop-up was refused for want of a tap, at `now`. `siteAllows`: the user allowed pop-ups
    /// for this page's site, and the pop-up came from the site itself (not a frame of another
    /// site).
    public mutating func refused(siteAllows: Bool, at now: ContinuousClock.Instant) -> Outcome {
        if siteAllows, opened < FixedChoices.popupsOpenedPerPage {
            opened += 1
            return .open
        }
        guard held < FixedChoices.popupsCountedPerPage else { return .drop }
        held += 1
        let afterTap = tapAfterTold.map { now - $0 <= FixedChoices.popupRetellAfterTap } ?? false
        return !told || afterTap ? .tell(count: held) : .hold(count: held)
    }

    /// The shell showed the notice.
    public mutating func didTell() {
        told = true
        tapAfterTold = nil
    }

    /// A real tap on the page at `now`.
    public mutating func userTapped(at now: ContinuousClock.Instant) {
        if told { tapAfterTold = now }
    }

    /// The notice's line: "Pop-up blocked", or "3 pop-ups blocked" once several were.
    public static func notice(count: Int) -> String {
        count <= 1 ? String(localized: "Pop-up blocked") : String(localized: "\(count) pop-ups blocked")
    }

    /// Whether Site Settings shows Pop-ups for the page: while the site is allowed (so it can be
    /// taken back), or once the page held one back. A site that never tried has no row, as a
    /// permission it never asked for has none.
    public static func showsSiteSetting(allowed: Bool, heldOnPage: Int) -> Bool {
        allowed || heldOnPage > 0
    }
}
