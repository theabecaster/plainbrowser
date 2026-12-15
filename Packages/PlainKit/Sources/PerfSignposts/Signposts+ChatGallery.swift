import Foundation

/// A chat's gallery in Info (docs/research/chat-gallery-design.md §9).
extension Signposts {
    /// Interval: a tab asked for, to its first items on screen (Info's opening, or a tab change).
    public static let messagesGalleryOpen: StaticString = "messages.gallery.open"
    /// A tab picked (event; the tab's name).
    public static let messagesGalleryTab: StaticString = "messages.gallery.tab"
    /// Interval: one page read and applied.
    public static let messagesGalleryPage: StaticString = "messages.gallery.page"
    /// Interval: one tile's picture decoded.
    public static let messagesGalleryDecode: StaticString = "messages.gallery.decode"
    /// Interval: a drag of the gallery, to rest.
    public static let messagesGalleryScroll: StaticString = "messages.gallery.scroll"
    /// Interval: the link finder's pass over a chat's waiting messages.
    public static let messagesGalleryLinks: StaticString = "messages.gallery.links"
    /// Pin and Unpin on an item (events).
    public static let messagesGalleryPin: StaticString = "messages.gallery.pin"
    public static let messagesGalleryUnpin: StaticString = "messages.gallery.unpin"
    /// Interval: a Pin or Unpin tap, to the first display frame showing the move's first motion
    /// (fade-out or crossfade), or its cancel.
    public static let messagesGalleryPinTapToMotion: StaticString = "messages.gallery.pinTapToMotion"
    /// A phase along a Pin or Unpin tap's path to its first motion frame (event; phase name).
    public static let messagesGalleryPinTapPhase: StaticString = "messages.gallery.pinTapPhase"
    /// An item opened: the viewer, Post View, a tab, Quick Look (event; which).
    public static let messagesGalleryOpenItem: StaticString = "messages.gallery.openItem"
    /// Save, Share or Copy Link from an item's menu (event; which).
    public static let messagesGalleryAction: StaticString = "messages.gallery.action"
    /// Show in Chat (event).
    public static let messagesGalleryShowInChat: StaticString = "messages.gallery.showInChat"
    /// Interval: an action on an item held at the gate (a tap during a read again), to when it
    /// runs or is refused. A tap must never feel slow: its length is the wait the user feels.
    public static let messagesGalleryGateHold: StaticString = "messages.gallery.gateHold"
    /// Interval: a read again landing, on the main thread: the visit told, the list worked out and
    /// applied. A scroll frame is dropped if it passes one frame.
    public static let messagesGalleryReadAgainApply: StaticString = "messages.gallery.readAgainApply"
    /// The cover's Show All (event).
    public static let messagesGalleryShowAll: StaticString = "messages.gallery.showAll"
    /// Interval: preparing section steps or a snapshot on the main thread during a landing.
    public static let messagesGalleryLandingSteps: StaticString = "messages.gallery.landing.steps"
    /// Interval: each diffable data source apply call on the main thread during a landing.
    public static let messagesGalleryLandingApply: StaticString = "messages.gallery.landing.apply"
    /// Interval: the collection view layout pass following a landing apply.
    public static let messagesGalleryLandingLayout: StaticString = "messages.gallery.landing.layout"
    /// Interval: redrawing visible cells and section headers on the main thread during a landing.
    public static let messagesGalleryLandingRedraw: StaticString = "messages.gallery.landing.redraw"
    /// Interval: enqueueing and delivering visit notes on the main thread during a landing.
    public static let messagesGalleryLandingNotes: StaticString = "messages.gallery.landing.notes"
    /// Interval: cover rule, chrome, and landing state work on the main thread.
    public static let messagesGalleryLandingCover: StaticString = "messages.gallery.landing.cover"
    /// Interval: checking the open viewer, Quick Look, or Share lease after a landing apply.
    public static let messagesGalleryLandingLease: StaticString = "messages.gallery.landing.lease"
    /// Interval: resuming apply waiters and opening deferred actions or gate-held taps after a landing.
    public static let messagesGalleryLandingDeferred: StaticString = "messages.gallery.landing.deferred"
    /// A ready landing yielded on main for in-flight gate-held actions to finish first (event).
    public static let messagesGalleryLandingWaitForHold: StaticString = "messages.gallery.landing.waitForHold"
    /// A landing's one-frame display-link bound expired while waiting on in-flight gate-held actions (event).
    public static let messagesGalleryLandingWaitBound: StaticString = "messages.gallery.landing.waitBound"
}
