import Foundation

/// Whether a start screen that comes is made in front of the person: blank paper, its parts pressed
/// up out of it, color, words (docs/decisions.md, "The start screen, pressed into the paper").
/// Pure, so the whole table is tested on macOS; the shell fills in what it sees.
public enum StartMaking: Equatable, Sendable {
    /// The start screen is simply there, as before.
    case plain
    /// Made in full: nothing covers it.
    case made
    /// Made first, the keyboard up at once; the search sheet comes over it
    /// `FixedChoices.newTabSheetDelay` later, or at the first key, paste, dictation or tap.
    case madeThenSearch
    /// At rest already, under the other mode's page folding away: one motion at a time. The keyboard
    /// and the sheet come as for a made one.
    case restsThenSearch

    /// How the start screen came.
    public enum Door: CaseIterable, Sendable {
        /// New Tab by hand, or by a command while Plain is open.
        case newTab
        /// The swipe past the last tab: the card that slid in already shows it finished.
        case swipe
        /// New Tab where an untouched start screen is already on screen.
        case takesFallback
        /// The last tab closed: no field opens.
        case lastTabClosed
        /// Launch, the intro's end, a restored or synced tab, another profile, a page on its way.
        case other
    }

    /// - Parameters:
    ///   - canPlay: nothing asks for less motion (Reduce Motion, Low Power Mode, a hot phone,
    ///     VoiceOver). Whether the paper can have this look (its pictures made, no flat paper, large
    ///     text or offer) is known only as it takes it: where it can't, the sheet waits for nothing.
    ///   - searchCoversIt: the open search covers the place from its first frame whatever the order:
    ///     the Duo's inner screen and the iPad, where the field's card hangs from the top bar.
    ///   - folds: the page of the mode left is folding away as paper (`PaperFold`), or back over it.
    ///   - sinceLast: seconds since the last one was made; nil for never.
    public static func decide(_ door: Door, canPlay: Bool, searchCoversIt: Bool, folds: Bool = false, sinceLast: TimeInterval?) -> StartMaking {
        guard canPlay else { return .plain }
        if folds { return door == .newTab && !searchCoversIt ? .restsThenSearch : .plain }
        if let sinceLast, sinceLast < FixedChoices.startMakingRest { return .plain }
        switch door {
        case .newTab: return searchCoversIt ? .plain : .madeThenSearch
        case .lastTabClosed: return .made
        case .swipe, .takesFallback, .other: return .plain
        }
    }
}
