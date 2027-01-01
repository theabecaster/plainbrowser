import Foundation

/// What a chat's gallery decides.
extension FixedChoices {
    /// The most gallery pins the account's settings record carries: about 10 KB of the record's 64
    /// KiB. Past it a pin stays on the phone that made it, never dropped.
    public static let messagesGalleryPinsSynced = 200
    /// A gallery tile is at most this wide: columns are the fewest that keep every tile under it,
    /// three at least (the SE: 3 of 124 pt; most phones: 4 of about 100; a 580 pt sheet: 5).
    public static let messagesGalleryTileMaxWidth: Double = 132
    public static let messagesGalleryMinColumns = 3
    /// The gap between tiles, as the Photos app's grid.
    public static let messagesGalleryTileGap: Double = 2
    /// Pictures decoded at once while scrolling: enough to keep ahead of a fling, few enough that
    /// the decoder never takes the cores the scroll needs.
    public static let messagesGalleryDecodes = 4
    /// How far ahead of the screen the next page is asked for, in screen heights.
    public static let messagesGalleryPageAhead: Double = 2
    /// Pages the viewer reads, at most, to find its next photo or video when they bring only ones
    /// already here; the next swipe near the end tries again.
    public static let messagesGalleryViewerPageTries = 5
    /// Pages read in a row at once when each brings only items the visit covers; past that the
    /// tab's cover waits for a scroll to it, so a covered chat is never read to its end for
    /// nothing.
    public static let messagesGalleryCoveredReads = 10
    /// Info's first height shows the first row of tiles and this share of the next: the list reads
    /// as going on below.
    public static let messagesGalleryFoldNextRow: Double = 0.3
    /// Show in Chat or a card's tap while the chat is already reading an earlier page: it waits
    /// for that page, checking every 100 ms, at most this many times (5 s), then gives up.
    public static let messagesGalleryRevealWaits = 50
    /// A window shorter than this (the Duo's inner screen in landscape, its outer screen, the SE)
    /// puts its header in one row, picture beside the name, so the tabs and a full row of tiles
    /// show at the first height.
    public static let messagesInfoCompactHeaderBelowHeight: Double = 700
    /// A Pin's move waits for the hold menu's close, which takes about 0.4 s; if its end never
    /// comes, the move starts after this, in seconds.
    public static let messagesGalleryMenuCloseWait: Double = 0.8
    /// Reads of an action's one item at the gate while the chat keeps changing under it; past them
    /// the action is refused rather than run on an answer older than the model.
    public static let messagesGalleryGateReads = 3
}
