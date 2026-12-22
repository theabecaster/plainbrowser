import Foundation

/// What a window remembers for the next launch when the app leaves (fix-relaunch-white, design
/// lead 2026-12-16): a picture is taken only of a page that has painted. Otherwise the last good
/// picture and its hint stay when they are of the same tab and address (only the time away moves
/// on); for another tab or address nothing pictures the page yet, so the hint stays without a
/// picture and the next launch shows the paper, never a white page or the wrong one. A page that
/// is white and painted is a fine picture: the paint decides, not the colour.
public enum LaunchSaveRules {
    public enum Choice: Equatable, Sendable {
        /// Picture the page and remember it.
        case snapshot
        /// Keep the remembered picture and hint; only the time away moves on.
        case keep
        /// Remember this tab and address with no picture: the paper at the next launch.
        case hintOnly
        /// Remember nothing: the next launch opens to search (a private page, a split, the
        /// reader, no page).
        case clear
    }

    /// - Parameters:
    ///   - shows: the window shows one remembered page (not private, not a split or the reader,
    ///     a tab with a page).
    ///   - painted: that page's current document has painted.
    ///   - holdUp: a remembered picture still stands over it (eased or not).
    ///   - sameAsRemembered: the remembered hint is of this tab and address.
    public static func choose(shows: Bool, painted: Bool, holdUp: Bool, sameAsRemembered: Bool) -> Choice {
        guard shows else { return .clear }
        // The picture over the page is the remembered one (never the pale version): it stays.
        if holdUp { return sameAsRemembered ? .keep : .hintOnly }
        if painted { return .snapshot }
        return sameAsRemembered ? .keep : .hintOnly
    }
}
