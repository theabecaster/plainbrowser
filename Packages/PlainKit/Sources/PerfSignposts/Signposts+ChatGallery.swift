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
}
