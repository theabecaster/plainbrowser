import Foundation

/// The pop-ups one page load tried to open without a tap, and what Plain does with each
/// (docs/decisions.md, "Pop-ups: held back without a tap, said once, allowed per site"). A tab's
/// engine keeps one per page load.
///
/// On a site the user allowed, a pop-up from the site itself opens, up to
/// `FixedChoices.popupsOpenedPerPage`. Any other is held back; after the first notice it comes back
/// only once the user has tapped the page again, never by itself.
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

    public private(set) var held = 0
    /// Pop-ups an allowed site opened by itself this page load.
    public private(set) var opened = 0
    /// The notice went up for this page load.
    public private(set) var told = false
    /// The last tap on the page after the notice went up.
    private var tapAfterTold: ContinuousClock.Instant?

    public init() {}

    /// A pop-up was refused for want of a tap. `siteAllows`: the user allowed pop-ups for this
    /// page's site, and the pop-up came from the site itself (not a frame of another site).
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

    public mutating func didTell() {
        told = true
        tapAfterTold = nil
    }

    /// A real tap on the page at `now`.
    public mutating func userTapped(at now: ContinuousClock.Instant) {
        if told { tapAfterTold = now }
    }

    public static func notice(count: Int) -> String {
        count <= 1 ? String(localized: "Pop-up blocked") : String(localized: "\(count) pop-ups blocked")
    }

    /// Whether Site Settings shows Pop-ups for the page: while the site is allowed (so it can be
    /// taken back), or once the page held one back.
    public static func showsSiteSetting(allowed: Bool, heldOnPage: Int) -> Bool {
        allowed || heldOnPage > 0
    }
}
