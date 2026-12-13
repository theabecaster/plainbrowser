import Foundation

/// What a chat's gallery decides (docs/research/chat-gallery-design.md; lane `chat-gallery`).
extension FixedChoices {
    /// The most gallery pins the account's settings record carries. A pin is about 50 bytes in the
    /// sealed JSON, so 200 are about 10 KB of the record's 64 KiB, beside up to 500 hidden marks
    /// and the trust entries. Past it a pin stays on the phone that made it, never dropped.
    public static let messagesGalleryPinsSynced = 200
    /// The most serialized JSON bytes the `gallery_pins` section of the account's settings record
    /// may take. The sealed record is capped at 64 KiB (`AccountData.settingsMaxBlobBytes`,
    /// 64,507 JSON bytes after envelope, header and 1 KiB padding) and also carries up to 500
    /// hidden marks (~20–40 KB), trust entries and chat pins. 14,000 bytes fits 200 pins across
    /// 20 chats (~10 KB) while keeping 200 pins spread across 200 chats or long keys from
    /// exceeding the record limit and blocking unrelated settings sync; overflow stays local-only.
    public static let messagesGalleryPinsSyncedBytes = 14_000
    /// A gallery tile is at most this wide: columns are the fewest that keep every tile under it,
    /// three at least (the SE: 3 of 124 pt; most phones: 4 of about 100; a 580 pt sheet: 5). From
    /// the bounds, never the device.
    public static let messagesGalleryTileMaxWidth: Double = 132
    public static let messagesGalleryMinColumns = 3
    /// The gap between tiles, as the Photos app's grid.
    public static let messagesGalleryTileGap: Double = 2
    /// Pictures decoded at once while scrolling: enough to keep ahead of a fling, few enough that
    /// the decoder never takes the cores the scroll needs.
    public static let messagesGalleryDecodes = 4
    /// How far ahead of the screen the next page is asked for, in screen heights.
    public static let messagesGalleryPageAhead: Double = 2
    /// Pages the viewer reads, at most, to find its next photo or video when the pages it reads
    /// bring only ones not here yet; after that it ends where it is, and the next swipe near the
    /// end tries again. Bounds the reads one swipe can cause.
    public static let messagesGalleryViewerPageTries = 5
    /// Pages read in a row at once when each brings only items the visit covers (nothing on
    /// screen asks for the next): 10 pages are 400 messages; past that the tab's cover waits for
    /// a scroll to it. Keeps a covered chat from being read to its end for nothing.
    public static let messagesGalleryCoveredReads = 10
    /// Info's first height shows the first row of tiles and this share of the next: the list
    /// reads as going on below (lead, 2026-12-10).
    public static let messagesGalleryFoldNextRow: Double = 0.3
    /// Show in Chat or a card's tap while the chat is already reading an earlier page: it waits
    /// for that page, checking every 100 ms, at most this many times (5 s), then gives up.
    public static let messagesGalleryRevealWaits = 50
    /// A window shorter than this (the Duo's inner screen in landscape, its outer screen, the SE)
    /// puts its header in one row, picture beside the name, so the tabs
    /// and a full row of tiles show at the first height (lead, 2026-12-11).
    public static let messagesInfoCompactHeaderBelowHeight: Double = 700
    /// A Pin's move waits for the hold menu's close (its preview goes back to the tile's place
    /// first). The close takes about 0.4 s; if its end never comes, the move starts after this,
    /// in seconds, so a pin is never left unmoved.
    public static let messagesGalleryMenuCloseWait: Double = 0.8
    /// Reads of an action's one item at the gate while the chat keeps changing under it (each
    /// read is one message, about a millisecond): three cover a burst of changes; past them the
    /// action is refused rather than run on an answer older than the model.
    public static let messagesGalleryGateReads = 3
}
