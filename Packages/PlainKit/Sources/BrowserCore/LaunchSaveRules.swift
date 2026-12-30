import Foundation

/// What a window remembers for the next launch when the app leaves. A picture is taken only of a
/// page that has painted (the paint decides, not the colour). Otherwise the last good picture stays
/// when it is of the same tab and address; for another one the hint stays without a picture and the
/// next launch shows the paper, never a white page or the wrong one.
public enum LaunchSaveRules {
    public enum Choice: Equatable, Sendable {
        case snapshot
        /// Keep the remembered picture and hint; only the time away moves on.
        case keep
        /// Remember this tab and address with no picture: the paper at the next launch.
        case hintOnly
        /// Remember nothing: the next launch opens to search (a private page, a split, the reader,
        /// no page).
        case clear
    }

    /// - Parameters:
    ///   - shows: the window shows one remembered page (not private, a split or the reader).
    ///   - painted: that page's current document has painted.
    ///   - holdUp: a remembered picture still stands over it.
    ///   - sameAsRemembered: the remembered hint is of this tab and address.
    public static func choose(shows: Bool, painted: Bool, holdUp: Bool, sameAsRemembered: Bool) -> Choice {
        guard shows else { return .clear }
        // The picture over the page is the remembered one: it stays.
        if holdUp { return sameAsRemembered ? .keep : .hintOnly }
        if painted { return .snapshot }
        return sameAsRemembered ? .keep : .hintOnly
    }
}
